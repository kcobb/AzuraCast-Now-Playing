package Plugins::AzuraCastNowPlaying::Plugin;

use strict;
use warnings;

use base qw(Slim::Plugin::OPMLBased);

use Slim::Formats::RemoteMetadata;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);

use Plugins::AzuraCastNowPlaying::API;

my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.azuracastnowplaying',
	defaultLevel => 'WARN',
	description  => 'PLUGIN_AZURACASTNOWPLAYING',
});

my $prefs = preferences('plugin.azuracastnowplaying');

my %registered;

sub initPlugin {
	my $class = shift;

	$prefs->init({
		servers    => [],
		autodetect => 1,
	});

	_registerHandlers();
	$prefs->setChange(\&_registerHandlers, 'servers');

	if (main::WEBUI) {
		require Plugins::AzuraCastNowPlaying::Settings;
		Plugins::AzuraCastNowPlaying::Settings->new;
	}

	$class->SUPER::initPlugin(
		feed   => \&handleFeed,
		tag    => 'azuracastnowplaying',
		menu   => 'radios',
		is_app => 1,
		weight => 50,
	);
}

sub getDisplayName { 'PLUGIN_AZURACASTNOWPLAYING' }

sub playerMenu { 'RADIO' }

# Register metadata hooks for AzuraCast-looking URLs and for every configured
# server host. Tie::RegexpHash has no unregister, so stale host patterns stay
# registered; API::isHandled() re-checks the current prefs on every call.
sub _registerHandlers {
	my @patterns = ($Plugins::AzuraCastNowPlaying::API::AUTO_RE);

	for my $server (Plugins::AzuraCastNowPlaying::API::servers()) {
		my ($host) = $server =~ m{^https?://([^/:?#]+)}i or next;
		push @patterns, qr{^https?://\Q$host\E(?:[:/?#]|$)}i;
	}

	for my $re (@patterns) {
		next if $registered{"$re"}++;

		main::INFOLOG && $log->is_info && $log->info("Registering metadata handlers for $re");

		Slim::Formats::RemoteMetadata->registerProvider(
			match => $re,
			func  => \&Plugins::AzuraCastNowPlaying::API::provider,
		);

		Slim::Formats::RemoteMetadata->registerParser(
			match => $re,
			func  => \&Plugins::AzuraCastNowPlaying::API::parser,
		);
	}
}

# ---------------------------------------------------------------------------
# Browse menu: servers -> stations
# ---------------------------------------------------------------------------

sub handleFeed {
	my ($client, $cb, $args) = @_;

	my @servers = Plugins::AzuraCastNowPlaying::API::servers();

	if (!@servers) {
		return $cb->({ items => [{
			name => cstring($client, 'PLUGIN_AZURACASTNOWPLAYING_NO_SERVERS'),
			type => 'text',
		}] });
	}

	return _stationsFeed($client, $cb, $args, $servers[0]) if @servers == 1;

	$cb->({ items => [ map {
		{
			name        => $_,
			type        => 'link',
			url         => \&_stationsFeed,
			passthrough => [ $_ ],
		}
	} @servers ] });
}

sub _stationsFeed {
	my ($client, $cb, $args, $server) = @_;

	Plugins::AzuraCastNowPlaying::API::fetchAllNowPlaying($server, sub {
		my $list = shift;

		if (!$list) {
			return $cb->({ items => [{ name => cstring($client, 'PLUGIN_AZURACASTNOWPLAYING_ERROR'), type => 'text' }] });
		}

		my @items;
		for my $np (sort { lc($a->{station}{name} // '') cmp lc($b->{station}{name} // '') } grep { ref $_->{station} } @$list) {
			my $st = $np->{station};
			next if defined $st->{is_public} && !$st->{is_public};

			my ($mount) = grep { $_->{is_default} } @{ $st->{mounts} || [] };
			my $url = ($mount && $mount->{url}) || $st->{listen_url} or next;

			my $meta = Plugins::AzuraCastNowPlaying::API::buildMeta($np, 'now_playing');
			my $line2 = join(' - ', grep { $_ } $meta->{artist}, $meta->{title});
			$line2 = cstring($client, 'PLUGIN_AZURACASTNOWPLAYING_LIVE') . ": $line2" if $np->{live} && $np->{live}{is_live};

			push @items, {
				name        => $st->{name},
				line1       => $st->{name},
				line2       => $line2,
				description => $st->{description},
				image       => $meta->{cover},
				type        => 'audio',
				url         => $url,
				play        => $url,
				on_select   => 'play',
			};
		}

		@items = ({ name => cstring($client, 'PLUGIN_AZURACASTNOWPLAYING_NO_STATIONS'), type => 'text' }) unless @items;

		$cb->({ items => \@items });
	});
}

1;
