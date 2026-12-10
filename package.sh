#!/bin/sh
# Build an installable zip of the plugin and regenerate repo/repo.xml.
#
#   ./package.sh                      # uses the default BASE_URL below
#   BASE_URL=https://host/path ./package.sh
#
# Upload both repo/repo.xml and the zip to BASE_URL.
set -e
cd "$(dirname "$0")"

BASE_URL=${BASE_URL:-https://www.stablescripts.com/lms-plugins}

field() { sed -n "s:.*<$1>\(.*\)</$1>.*:\1:p" AzuraCastNowPlaying/install.xml | head -1; }
VERSION=$(field version)
CREATOR=$(field creator)
EMAIL=$(field email)
OUT="AzuraCastNowPlaying-$VERSION.zip"
rm -f "$OUT"
# Reproducible build: fixed timestamps, sorted entries, no extra attributes,
# so the same source always gives the same SHA1.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -r AzuraCastNowPlaying/. "$STAGE/"
find "$STAGE" -exec touch -h -d '2020-01-01 00:00:00 UTC' {} +
(cd "$STAGE" && find . -type f ! -path '*/.git*' | sed 's:^\./::' | LC_ALL=C sort | TZ=UTC zip -qX -@ "$OLDPWD/$OUT")
SHA=$(sha1sum "$OUT" | cut -d' ' -f1)

mkdir -p repo
cat > repo/repo.xml <<EOF
<?xml version="1.0"?>
<extensions>
	<details>
		<title lang="EN">StableScripts - Lyrion Music Server Plugins</title>
	</details>
	<plugins>
		<plugin name="AzuraCastNowPlaying" version="$VERSION" minTarget="8.0" maxTarget="*">
			<title lang="EN">AzuraCast Now Playing</title>
			<desc lang="EN">Shows album artwork, artist, title and album for AzuraCast radio streams using the AzuraCast now-playing API, and lets you browse and favorite the stations on your AzuraCast servers. Unofficial, not affiliated with the AzuraCast project.</desc>
			<url>$BASE_URL/$OUT</url>
			<sha>$SHA</sha>
			<creator>$CREATOR</creator>
			<email>$EMAIL</email>
		</plugin>
	</plugins>
</extensions>
EOF

echo "zip:      $OUT"
echo "sha1:     $SHA"
echo "repo.xml: repo/repo.xml  (publish at $BASE_URL/repo.xml)"
