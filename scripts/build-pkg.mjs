import { cp, mkdir, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { root, app, identity, capture, run } from './common.mjs';

// Direct website distribution: keep the ordinary app and all plug-in features.
const localOnly = process.argv.includes('--skip-notarize');
const installerIdentity = 'Developer ID Installer: Dzmitry Sharko (W37L5728Y6)';
const identities = capture('security', ['find-identity', '-v']);
for (const name of [identity, installerIdentity]) {
  if (!identities.includes(name)) throw new Error(`Missing release certificate: ${name}`);
}
const profile = process.env.NOTARY_PROFILE || 'canary-notary';
if (!localOnly) capture('xcrun', ['notarytool', 'history', '--keychain-profile', profile, '--output-format', 'json']);

await run('npm', ['run', 'build:app']);
await run(join(app, 'Contents/MacOS/Sounder'), ['--distribution-test']);
const version = capture('plutil', ['-extract', 'CFBundleShortVersionString', 'raw', join(app, 'Contents/Info.plist')]);
if (!/^\d+\.\d+\.\d+$/.test(version)) throw new Error(`Invalid release version: ${version}`);
const directory = join(root, 'build/WebsitePackage');
const payload = join(directory, 'payload');
const stagedApp = join(payload, 'Sounder.app');
const component = join(directory, 'Sounder-component.pkg');
const components = join(directory, 'components.plist');
const distribution = join(directory, 'distribution.xml');
const pkg = join(root, `build/Sounder-${version}.pkg`);
await rm(directory, { recursive: true, force: true });
await mkdir(payload, { recursive: true });
await cp(app, stagedApp, { recursive: true });
await run('xattr', ['-cr', stagedApp]);
const timestamp = localOnly ? '--timestamp=none' : '--timestamp';
await run('codesign', ['--force', '--sign', identity, '--options', 'runtime', timestamp,
  join(stagedApp, 'Contents/Helpers/AudioEncoder')]);
await run('codesign', ['--force', '--sign', identity, '--options', 'runtime', timestamp,
  '--entitlements', join(root, 'Sounder/Sounder.entitlements'), stagedApp]);
await run('codesign', ['--verify', '--deep', '--strict', stagedApp]);
const entitlements = capture('codesign', ['-d', '--entitlements', '-', stagedApp]);
// New macOS prints DER entitlements as a typed dictionary; older versions use XML.
if (entitlements.includes('com.apple.security.app-sandbox') || entitlements.includes('com.apple.security.get-task-allow')) {
  throw new Error('The website release must not contain sandbox or debugging entitlements.');
}
await run('pkgbuild', ['--analyze', '--root', payload, components]);
await run('plutil', ['-replace', '0.BundleIsRelocatable', '-bool', 'NO', components]);
await run('pkgbuild', ['--root', payload, '--component-plist', components,
  '--identifier', 'enotix.Sounder.pkg', '--version', version, '--install-location', '/Applications', component]);
await writeFile(distribution, `<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>Sounder</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64" />
  <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true" />
  <volume-check><allowed-os-versions><os-version min="14.0" /></allowed-os-versions></volume-check>
  <choices-outline><line choice="default"><line choice="sounder" /></line></choices-outline>
  <choice id="default" />
  <choice id="sounder" visible="false"><pkg-ref id="enotix.Sounder.pkg" /></choice>
  <pkg-ref id="enotix.Sounder.pkg" version="${version}">Sounder-component.pkg</pkg-ref>
</installer-gui-script>
`);
await rm(pkg, { force: true });
await run('productbuild', ['--distribution', distribution, '--package-path', directory,
  '--sign', installerIdentity, timestamp, pkg]);
await run('pkgutil', ['--check-signature', pkg]);
if (!localOnly) {
  await run('xcrun', ['notarytool', 'submit', pkg, '--keychain-profile', profile, '--wait']);
  await run('xcrun', ['stapler', 'staple', pkg]);
  await run('xcrun', ['stapler', 'validate', pkg]);
  await run('spctl', ['--assess', '--type', 'install', '--verbose=2', pkg]);
}
console.log(`${localOnly ? 'Local signed package (not notarized)' : 'Notarized website package'}: ${pkg}`);
