package Plugins::AzuraCastNowPlaying::Settings;

use strict;
use warnings;

use base qw(Slim::Web::Settings);

use Slim::Utils::Prefs;

use Plugins::AzuraCastNowPlaying::API;

my $prefs = preferences('plugin.azuracastnowplaying');

sub name { 'PLUGIN_AZURACASTNOWPLAYING' }

sub page { 'plugins/AzuraCastNowPlaying/settings/basic.html' }

sub prefs { return ($prefs, qw(autodetect)) }

sub handler {
	my ($class, $client, $params, @args) = @_;

	if ($params->{saveSettings}) {
		my %seen;
		my @servers = grep { !$seen{lc $_}++ }
			map { Plugins::AzuraCastNowPlaying::API::normalizeServer($_) }
			split /[\r\n,\s]+/, ($params->{servers} // '');

		$prefs->set(servers => [ grep { $_ } @servers ]);

		# unchecked checkboxes are not submitted
		$params->{pref_autodetect} ||= 0;
	}

	$params->{servers} = join("\n", @{ $prefs->get('servers') || [] });

	return $class->SUPER::handler($client, $params, @args);
}

1;
