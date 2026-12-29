// feed.mjs <ios|tvos> <stable|nightly> <address> : out/<system>.json, the AltStore source that offers the app package.sh
// made as a download from the address.
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('..', import.meta.url));
const [system, channel, address] = process.argv.slice(2);
const nightly = channel === 'nightly';
const device = system === 'tvos' ? 'Apple TV' : 'iPhone and iPad';
const app = join(root, 'build/Payload/AIOStreams.app');

const json = (plist) =>
  JSON.parse(
    execFileSync('plutil', ['-convert', 'json', '-o', '-', '-'], {
      input: plist,
    })
  );
const info = json(readFileSync(join(app, 'Info.plist')));
// Unsigned archives have no signature to read. XcodeGen's entitlements file is the source for those;
// signed archives can still be inspected directly.
const entitlementFile = join(
  root,
  `build/AIOStreams-${system === 'tvos' ? 'tvOS' : 'iOS'}/App.entitlements`
);
let entitlementNames = [];
if (existsSync(entitlementFile)) {
  entitlementNames = Object.keys(json(readFileSync(entitlementFile)));
} else {
  try {
    const signed = execFileSync('codesign', ['-d', '--entitlements', '-', '--xml', app]);
    entitlementNames = Object.keys(json(signed));
  } catch {
    entitlementNames = [];
  }
}

const icon =
  'https://raw.githubusercontent.com/Viren070/AIOStreams/main/packages/apple/Resources/iOS/Assets.xcassets/AppIcon.appiconset/icon.png';
const about = {
  subtitle: `Your catalogs, streams and Live TV on ${device}.`,
  iconURL: icon,
  tintColor: '#6152DF',
};

const source = {
  name: `AIOStreams for ${device}${nightly ? ', nightly' : ''}`,
  identifier: `${info.CFBundleIdentifier}.${system}${nightly ? '.nightly' : ''}`,
  ...about,
  website: 'https://aiostreams.org/apps/apple',
  apps: [
    {
      name: 'AIOStreams',
      bundleIdentifier: info.CFBundleIdentifier,
      developerName: 'Viren070',
      ...about,
      localizedDescription:
        'The AIOStreams app signs in to your AIOStreams configuration or a Jellyfin server, and plays your streams natively.',
      category: 'entertainment',
      // AltStore refuses an app that asks for more than is listed here.
      appPermissions: {
        entitlements: entitlementNames,
        privacy: Object.fromEntries(
          Object.entries(info).filter(([key]) =>
            key.endsWith('UsageDescription')
          )
        ),
      },
      versions: [
        {
          version: info.CFBundleShortVersionString,
          buildVersion: info.CFBundleVersion,
          date: new Date().toISOString(),
          downloadURL: address,
          size: statSync(join(root, `out/aiostreams-${system}.ipa`)).size,
          minOSVersion: info.MinimumOSVersion,
        },
      ],
    },
  ],
  news: [],
};
writeFileSync(
  join(root, `out/${system}.json`),
  JSON.stringify(source, null, 2)
);
