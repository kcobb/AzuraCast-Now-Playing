package Plugins::AzuraCastNowPlaying::API;

# Maps AzuraCast stream URLs to their now-playing API endpoint, fetches and
# caches now-playing data, and provides metadata (incl. artwork) to LMS.
#
# Two hooks are used (see Slim::Formats::RemoteMetadata):
#   provider() - called whenever a UI asks for the current track's metadata.
#                Must not block: returns cached data and refreshes in the
#                background when it's stale.
#   parser()   - called when in-stream ICY metadata arrives (i.e. the song
#                changed). Triggers an immediate API lookup and applies the
#                result after the player's buffer delay, so the artwork
#                changes at the same time as the audio. Always returns 0 so
#                LMS keeps doing its normal ICY title handling.

use strict;
use warnings;

use JSON::XS::VersionOneAndTwo;
use Time::HiRes;

use Slim::Control::Request;
use Slim::Music::Info;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Player::Client;
use Slim::Utils::Log;
use Slim::Utils::Prefs;
use Slim::Utils::Strings qw(cstring);
use Slim::Utils::Timers;
use Slim::Utils::Unicode;

my $log   = logger('plugin.azuracastnowplaying');
my $prefs = preferences('plugin.azuracastnowplaying');

use constant HTTP_TIMEOUT   => 10;
use constant NEGATIVE_TTL   => 600;   # don't retry a non-AzuraCast URL for 10 min
use constant FRESH_FOR      => 3;     # API data younger than this is reused even when "forced"
use constant MIN_POLL       => 10;
use constant MAX_POLL       => 120;
use constant ICY_RETRIES    => 4;     # API may lag the stream by a few seconds
use constant ICY_RETRY_WAIT => 4;

# Regex that recognises AzuraCast-style stream URLs
our $AUTO_RE = qr{^https?://[^/]+/(?:listen/[^/]+/|radio/\d+/|public/[^/]+/playlist)}i;

my %urlInfo;     # stream url => { key, api, base, shortcode } | { failed => expiry } | { resolving => [cbs] }
my %stations;    # key => { raw, meta, fetched, expires, inflight => [cbs] }
my %clientMeta;  # client id => key => { meta, expires }  (ICY-synchronised data)
my %watchers;    # key => client id => 1                   (clients playing this station)

sub now { Time::HiRes::time() }

# ---------------------------------------------------------------------------
# Configuration helpers
# ---------------------------------------------------------------------------

sub normalizeServer {
	my $s = shift // return;
	$s =~ s/^\s+|\s+$//g;
	return unless length $s;
	$s = "https://$s" unless $s =~ m{^https?://}i;
	$s =~ s{/+$}{};
	$s =~ s{/(?:api|public|listen)(?:/.*)?$}{}i;   # tolerate pasted deep links
	return $s;
}

sub servers {
	return grep { $_ } map { normalizeServer($_) } @{ $prefs->get('servers') || [] };
}

sub _hostOf {
	my ($host) = $_[0] =~ m{^https?://([^/:?#]+)}i;
	return lc($host // '');
}

sub isHandled {
	my $url = shift || return 0;
	return 1 if $prefs->get('autodetect') && $url =~ $AUTO_RE;
	my $host = _hostOf($url);
	return scalar grep { _hostOf($_) eq $host } servers();
}

# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

sub _getJSON {
	my ($url, $cb) = @_;

	main::DEBUGLOG && $log->is_debug && $log->debug("GET $url");

	Slim::Networking::SimpleAsyncHTTP->new(
		sub {
			my $http = shift;
			my $json = eval { from_json($http->content) };
			if ($@ || !ref $json) {
				$log->warn("Invalid JSON from $url: " . ($@ || 'not an object'));
				return $cb->();
			}
			$cb->($json);
		},
		sub {
			my ($http, $error) = @_;
			main::INFOLOG && $log->is_info && $log->info("Request failed for $url: $error");
			$cb->();
		},
		{ timeout => HTTP_TIMEOUT, cache => 0 },
	)->get($url, 'Accept' => 'application/json');
}

# ---------------------------------------------------------------------------
# Stream URL -> station resolution
# ---------------------------------------------------------------------------

sub _splitUrl {
	my $url = shift;
	my ($scheme, $host, $port, $path) = $url =~ m{^(https?)://([^/:?#]+)(?::(\d+))?(/[^?#]*)?}i
		or return;
	my $u = { scheme => lc $scheme, host => lc $host, port => $port, path => $path || '/' };
	($u->{shortcode}) = $u->{path} =~ m{^/(?:listen|hls|public)/([^/]+)}i;
	return $u;
}

# Comparable form of a stream URL: no scheme/query/default port, and the
# AzuraCast proxy form /radio/8000/x is treated as :8000/x
sub _normalizeStreamUrl {
	my $u = _splitUrl(shift || '') or return '';
	my $port = $u->{port};
	my $path = $u->{path};
	if ($path =~ s{^/radio/(\d+)(/|$)}{/}) { $port = $1 }
	$port = '' if !$port || $port == 80 || $port == 443;
	$path =~ s{/+$}{};
	return lc("$u->{host}" . ($port ? ":$port" : '')) . $path;
}

sub _candidateBases {
	my $u = shift;
	my @bases = grep { _hostOf($_) eq $u->{host} } servers();
	push @bases, "$u->{scheme}://$u->{host}" . ($u->{port} ? ":$u->{port}" : '');
	push @bases, "https://$u->{host}", "http://$u->{host}";
	my %seen;
	return grep { !$seen{$_}++ } @bases;
}

sub resolve {
	my ($url, $cb) = @_;

	if (my $info = $urlInfo{$url}) {
		return $cb->($info) if $info->{key};
		return $cb->()      if $info->{failed} && $info->{failed} > now();
		if ($info->{resolving}) { push @{ $info->{resolving} }, $cb; return }
	}

	my $u = _splitUrl($url);
	if (!$u) {
		$urlInfo{$url} = { failed => now() + NEGATIVE_TTL };
		return $cb->();
	}

	my $entry = $urlInfo{$url} = { resolving => [$cb] };

	my $done = sub {
		my ($info, $json) = @_;
		my $cbs = $entry->{resolving} || [];

		if ($info) {
			main::INFOLOG && $log->is_info && $log->info("$url is AzuraCast station $info->{api}");
			$urlInfo{$url} = $info;
			_store($info, $json) if $json;
		}
		else {
			main::INFOLOG && $log->is_info && $log->info("$url is not a known AzuraCast stream");
			$urlInfo{$url} = { failed => now() + NEGATIVE_TTL };
		}

		$_->($info) for @$cbs;
	};

	my @bases = _candidateBases($u);

	if ($u->{shortcode}) {
		_tryShortcode(\@bases, $u->{shortcode}, $done);
	}
	else {
		_tryStationList(\@bases, $url, $done);
	}
}

sub _tryShortcode {
	my ($bases, $shortcode, $done) = @_;
	my @bases = @$bases;
	my $base  = shift @bases or return $done->();
	my $api   = "$base/api/nowplaying/$shortcode";

	_getJSON($api, sub {
		my $json = shift;
		if (ref $json eq 'HASH' && ref $json->{station} eq 'HASH') {
			return $done->({ key => $api, api => $api, base => $base, shortcode => $shortcode }, $json);
		}
		_tryShortcode(\@bases, $shortcode, $done);
	});
}

sub _stationUrls {
	my $st = shift || {};
	return grep { $_ } (
		$st->{listen_url}, $st->{hls_url}, $st->{playlist_pls_url}, $st->{playlist_m3u_url},
		(map { $_->{url} } @{ $st->{mounts}  || [] }),
		(map { $_->{url} } @{ $st->{remotes} || [] }),
	);
}

sub _tryStationList {
	my ($bases, $url, $done) = @_;
	my @bases = @$bases;
	my $base  = shift @bases or return $done->();
	my $want  = _normalizeStreamUrl($url);

	_getJSON("$base/api/nowplaying", sub {
		my $list = shift;
		if (ref $list eq 'ARRAY') {
			for my $np (@$list) {
				my $st = $np->{station} or next;
				if (grep { _normalizeStreamUrl($_) eq $want } _stationUrls($st)) {
					my $api = "$base/api/nowplaying/" . ($st->{shortcode} // $st->{id});
					return $done->({ key => $api, api => $api, base => $base, shortcode => $st->{shortcode} }, $np);
				}
			}
		}
		_tryStationList(\@bases, $url, $done);
	});
}

# ---------------------------------------------------------------------------
# Now-playing data
# ---------------------------------------------------------------------------

sub fetchAllNowPlaying {
	my ($server, $cb) = @_;
	_getJSON(normalizeServer($server) . '/api/nowplaying', sub {
		my $list = shift;
		$cb->(ref $list eq 'ARRAY' ? $list : undef);
	});
}

# Fetch now-playing for a resolved station. $force ignores the poll schedule
# (but still reuses data that is only a few seconds old).
sub fetchStation {
	my ($info, $cb, $force) = @_;
	my $st = $stations{ $info->{key} } ||= {};

	if ($st->{inflight}) {
		push @{ $st->{inflight} }, $cb if $cb;
		return;
	}

	my $age = now() - ($st->{fetched} || 0);
	if ($st->{meta} && ($age < FRESH_FOR || (!$force && $st->{expires} > now()))) {
		return $cb && $cb->($st);
	}

	$st->{inflight} = [ $cb ? $cb : () ];

	_getJSON($info->{api}, sub {
		my $json = shift;
		my $cbs  = delete $st->{inflight} || [];

		if (ref $json eq 'HASH' && ref $json->{station} eq 'HASH') {
			_store($info, $json);
		}
		else {
			# back off; keep serving whatever we had
			$st->{expires} = now() + MIN_POLL;
		}

		$_->($st) for @$cbs;
	});
}

sub _store {
	my ($info, $json) = @_;
	my $key = $info->{key};
	my $st  = $stations{$key} ||= {};

	my $oldId = $st->{meta} ? $st->{meta}{_id} : '';

	$st->{raw}     = $json;
	$st->{meta}    = buildMeta($json, 'now_playing');
	$st->{fetched} = now();

	my $remaining = $json->{now_playing} ? ($json->{now_playing}{remaining} // 0) : 0;
	$st->{expires} = now() + _clamp($remaining + 3, MIN_POLL, MAX_POLL);

	if (($st->{meta}{_id} // '') ne ($oldId // '')) {
		main::INFOLOG && $log->is_info && $log->info("$key now playing: " . ($st->{meta}{_text} // '?'));
		_notifyWatchers($key);
	}

	_schedulePoll($info);
}

sub buildMeta {
	my ($json, $which) = @_;

	my $np      = $json->{$which} || {};
	my $song    = $np->{song} || {};
	my $station = $json->{station} || {};
	my $live    = $json->{live} || {};

	my ($mount) = grep { $_->{is_default} } @{ $station->{mounts} || [] };
	$mount ||= ($station->{mounts} || [])->[0] || {};

	my ($artist, $title) = ($song->{artist}, $song->{title});
	if (!$title && $song->{text}) {
		($artist, $title) = $song->{text} =~ /^(.+?) - (.+)$/ ? ($1, $2) : (undef, $song->{text});
	}

	my $art = $song->{art};
	$art = $live->{art} if $live->{is_live} && $live->{art} && !$art;

	my $album = $song->{album};
	$album = $live->{streamer_name} if !$album && $live->{is_live} && $live->{streamer_name};

	my $type = ($mount->{format} ? uc($mount->{format}) . ' ' : '') . cstring(undef, 'RADIO');

	return {
		title    => $title || $station->{name},
		artist   => $artist || undef,
		album    => $album || undef,
		cover    => $art || undef,
		icon     => $art || undef,
		type     => $type,
		bitrate  => $mount->{bitrate} ? "$mount->{bitrate}kbps" : undef,

		# private, stripped before returning to LMS
		_id        => $song->{id} // $song->{text} // '',
		_text      => $song->{text} // join(' - ', grep { $_ } $artist, $title),
		_duration  => $np->{duration},
		_remaining => $np->{remaining},
		_station   => $station->{name},
	};
}

sub publicMeta {
	my $m = shift or return {};
	return { map { $_ => $m->{$_} } grep { !/^_/ && defined $m->{$_} && $m->{$_} ne '' } keys %$m };
}

sub _clamp {
	my ($v, $min, $max) = @_;
	return $v < $min ? $min : $v > $max ? $max : $v;
}

# ---------------------------------------------------------------------------
# Watchers / notifications / polling
# ---------------------------------------------------------------------------

sub _watch {
	my ($client, $info) = @_;
	$watchers{ $info->{key} }{ $client->id } = 1 if $client;
}

# Is $client still playing the station identified by $key?
sub _clientOnStation {
	my ($client, $key) = @_;
	return 0 unless $client && $client->isPlaying;
	my $song = $client->playingSong or return 0;
	for my $track (grep { $_ } $song->track, $song->currentTrack) {
		my $info = $urlInfo{ $track->url } or next;
		return 1 if ($info->{key} // '') eq $key;
	}
	return 0;
}

sub _activeClients {
	my $key = shift;
	my @clients;
	for my $id (keys %{ $watchers{$key} || {} }) {
		my $client = Slim::Player::Client::getClient($id);
		if (_clientOnStation($client, $key)) { push @clients, $client }
		else                                 { delete $watchers{$key}{$id} }
	}
	delete $watchers{$key} unless %{ $watchers{$key} || {} };
	return @clients;
}

sub _notify {
	my $client = shift;
	Slim::Control::Request::notifyFromArray($client, ['newmetadata']);
}

# Station data changed: refresh clients that are not driven by ICY sync
sub _notifyWatchers {
	my $key = shift;
	for my $client (_activeClients($key)) {
		my $cm = $clientMeta{ $client->id }{$key};
		_notify($client) unless $cm && $cm->{expires} > now();
	}
}

sub _schedulePoll {
	my $info = shift;
	my $key  = $info->{key};
	Slim::Utils::Timers::killTimers($key, \&_poll);
	return unless _activeClients($key);
	Slim::Utils::Timers::setTimer($key, $stations{$key}{expires}, \&_poll, $info);
}

sub _poll {
	my ($key, $info) = @_;
	return unless _activeClients($key);
	fetchStation($info, undef, 1);
}

# ---------------------------------------------------------------------------
# LMS hooks
# ---------------------------------------------------------------------------

sub provider {
	my ($client, $url) = @_;

	return {} unless isHandled($url);

	my $info = $urlInfo{$url};

	if (!$info || !$info->{key}) {
		resolve($url, sub {
			my $info = shift or return;
			_watch($client, $info);
			_schedulePoll($info);
			_notify($client) if $client;
		}) unless $info && ($info->{resolving} || ($info->{failed} && $info->{failed} > now()));
		return {};   # fall back to standard ICY metadata meanwhile
	}

	_watch($client, $info);

	my $st = $stations{ $info->{key} };
	if (!$st || !$st->{meta} || $st->{expires} < now()) {
		fetchStation($info, undef, 1);
	}

	if ($client) {
		my $cm = $clientMeta{ $client->id }{ $info->{key} };
		return publicMeta($cm->{meta}) if $cm && $cm->{expires} > now();
	}

	return publicMeta($st && $st->{meta});
}

sub parser {
	my ($client, $url, $metadata) = @_;

	return 0 unless $client && isHandled($url);
	return 0 unless defined $metadata && $metadata =~ /StreamTitle='(.*?)'(?:;|$)/s;

	my $icy = Slim::Utils::Unicode::utf8decode_guess($1);
	$icy =~ s/\s*[\r\n]+\s*//g;

	main::DEBUGLOG && $log->is_debug && $log->debug("ICY title for $url: $icy");

	resolve($url, sub {
		my $info = shift or return;
		_watch($client, $info);
		_syncToIcy($client, $info, $icy, 0);
	});

	return 0;   # let LMS handle the ICY title as usual
}

sub _norm {
	my $s = lc(shift // '');
	$s =~ s/[^\w]+//g;
	return $s;
}

sub _matchesIcy {
	my ($icy, $meta) = @_;
	my $i = _norm($icy);
	return 0 unless length $i;
	return 1 if _norm($meta->{_text}) eq $i;
	my $t = _norm($meta->{title});
	my $a = _norm($meta->{artist});
	return length($t) && index($i, $t) >= 0 && (!length($a) || index($i, $a) >= 0);
}

sub _syncToIcy {
	my ($client, $info, $icy, $attempt) = @_;
	my $key = $info->{key};

	fetchStation($info, sub {
		my $st   = shift;
		my $json = $st->{raw} or return;

		my $meta;
		for my $which (qw(now_playing playing_next)) {
			my $m = buildMeta($json, $which);
			if (_matchesIcy($icy, $m)) { $meta = $m; last }
		}

		if (!$meta && $icy ne '' && $attempt < ICY_RETRIES) {
			main::DEBUGLOG && $log->is_debug && $log->debug("API not yet at '$icy', retrying");
			Slim::Utils::Timers::setTimer($client, now() + ICY_RETRY_WAIT, sub {
				_syncToIcy($client, $info, $icy, $attempt + 1);
			});
			return;
		}

		if (!$meta) {
			# ICY title doesn't match the API (e.g. jingle, or custom ICY text):
			# don't pin this client, just follow the station's current data.
			delete $clientMeta{ $client->id }{$key};
			return _notify($client);
		}

		my $first = !$clientMeta{ $client->id }{$key};

		my $apply = sub {
			my $len = $meta->{_remaining} || $meta->{_duration} || 300;
			$clientMeta{ $client->id }{$key} = {
				meta    => $meta,
				expires => now() + _clamp($len + 30, 60, 1800),
			};
			main::INFOLOG && $log->is_info && $log->info("Artwork for " . $client->name . ": " . ($meta->{cover} // 'none'));
			_notify($client);
		};

		# Apply when the audio actually reaches the speakers (same delay LMS uses for ICY titles)
		if ($first) { $apply->() }
		else        { Slim::Music::Info::setDelayedCallback($client, $apply) }
	}, 1);   # always fetch fresh (data younger than FRESH_FOR is reused)
}

1;
