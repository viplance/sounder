import { mkdir, readFile, readdir, cp, rm } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { buildCodecs } from './build-codecs.mjs';
import { root, capture, run } from './common.mjs';

// --check produces a Developer ID sandbox build for local verification, never a submission.
const check = process.argv.includes('--check');
const team = 'W37L5728Y6';
const bundle = 'enotix.Sounder';
const signer = `Apple Distribution: Dzmitry Sharko (${team})`;
const installer = `3rd Party Mac Developer Installer: Dzmitry Sharko (${team})`;
const output = join(root, 'build/AppStore');
const archive = join(output, 'Sounder.xcarchive');
const app = join(archive, 'Products/Applications/Sounder.app');
const contents = join(app, 'Contents');
const buildNumber = process.env.BUILD_NUMBER;
if (!check && (!buildNumber || !/^[1-9]\d*$/.test(buildNumber))) {
  throw new Error('Set BUILD_NUMBER to a positive integer greater than the last App Store Connect upload.');
}

function decodeProfile(path) {
  const xml = capture('security', ['cms', '-D', '-i', path]);
  const value = key => xml.match(new RegExp(`<key>${key}</key>\\s*<(?:string|date)>([^<]+)</(?:string|date)>`))?.[1];
  if (value('application-identifier') !== `${team}.${bundle}` && value('com.apple.application-identifier') !== `${team}.${bundle}`) return false;
  return new Date(value('ExpirationDate')) > new Date() && !/<key>get-task-allow<\/key>\s*<true\s*\/>/.test(xml)
    && !xml.includes('<key>ProvisionedDevices</key>') && !xml.includes('<key>ProvisionsAllDevices</key>');
}
async function findProfile() {
  if (process.env.PROVISIONING_PROFILE) {
    if (decodeProfile(process.env.PROVISIONING_PROFILE)) return process.env.PROVISIONING_PROFILE;
    throw new Error('PROVISIONING_PROFILE must be an unexpired Mac App Store distribution profile for enotix.Sounder.');
  }
  for (const directory of ['Library/MobileDevice/Provisioning Profiles', 'Library/Developer/Xcode/UserData/Provisioning Profiles']) {
    const folder = join(homedir(), directory);
    for (const name of await readdir(folder).catch(() => [])) {
      if (!/\.(provisionprofile|mobileprovision)$/.test(name)) continue;
      const path = join(folder, name);
      try { if (decodeProfile(path)) return path; } catch {}
    }
  }
  throw new Error('Install a Mac App Store Connect distribution profile for enotix.Sounder or set PROVISIONING_PROFILE.');
}
let profile;
if (!check) {
  const identities = capture('security', ['find-identity', '-v']);
  for (const name of [signer, installer]) if (!identities.includes(name)) throw new Error(`Missing signing identity: ${name}`);
  profile = await findProfile();
}
const developerID = `Developer ID Application: Dzmitry Sharko (${team})`;
const localIdentities = check ? capture('security', ['find-identity', '-v', '-p', 'codesigning']) : '';
const identity = check ? (localIdentities.includes(developerID) ? developerID : '-') : signer;
if (identity === '-' && process.env.SOUNDER_ALLOW_ADHOC !== '1') throw new Error('Developer ID is unavailable. Rerun with signing-keychain access, or explicitly set SOUNDER_ALLOW_ADHOC=1 for unsigned development.');
buildCodecs();
await mkdir(output, { recursive: true });
await rm(archive, { recursive: true, force: true });
await run('xcodebuild', ['-project', 'Sounder.xcodeproj', '-scheme', 'Sounder', '-configuration', 'Release',
  '-destination', 'generic/platform=macOS', '-derivedDataPath', join(output, 'DerivedData'), '-archivePath', archive, 'archive',
  'CODE_SIGNING_ALLOWED=NO', 'ENABLE_APP_SANDBOX=YES', 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) APPSTORE',
  'CODE_SIGN_ENTITLEMENTS=Sounder/Sounder.AppStore.entitlements']);
if (buildNumber) await run('plutil', ['-replace', 'CFBundleVersion', '-string', buildNumber, join(contents, 'Info.plist')]);
await run('plutil', ['-replace', 'LSApplicationCategoryType', '-string', 'public.app-category.music', join(contents, 'Info.plist')]);
if (profile) await cp(profile, join(contents, 'embedded.provisionprofile'));
await run('xattr', ['-cr', app]);
const appEntitlements = join(output, 'Sounder-signing.entitlements');
await cp(join(root, 'Sounder/Sounder.AppStore.entitlements'), appEntitlements);
if (!check) {
  await run('plutil', ['-insert', 'com\\.apple\\.application-identifier', '-string', `${team}.${bundle}`, appEntitlements]);
  await run('plutil', ['-insert', 'com\\.apple\\.developer\\.team-identifier', '-string', team, appEntitlements]);
}
const signingFlags = check ? ['--timestamp=none'] : ['--timestamp'];
await run('codesign', ['--force', '--sign', identity, '--options', 'runtime', '--generate-entitlement-der', ...signingFlags,
  '--entitlements', join(root, 'Sounder/AudioEncoder.AppStore.entitlements'), join(contents, 'Helpers/AudioEncoder')]);
await run('codesign', ['--force', '--sign', identity, '--options', 'runtime', '--generate-entitlement-der', ...signingFlags,
  '--entitlements', appEntitlements, app]);
await run('codesign', ['--verify', '--deep', '--strict', app]);
const entitlements = capture('codesign', ['-d', '--entitlements', '-', '--xml', app]);
if (!/<key>com.apple.security.app-sandbox<\/key>\s*<true\s*\/>/.test(entitlements)
  || /<key>com.apple.security.get-task-allow<\/key>\s*<true\s*\/>/.test(entitlements)) throw new Error('Invalid distribution entitlements.');
await readFile(join(contents, 'Resources/PrivacyInfo.xcprivacy'));
if (check) {
  console.log(`Local sandbox verification build: ${app}\nSigning: ${identity}\nThis verification build cannot be submitted to App Store Connect.`);
} else {
  const pkg = join(output, 'Sounder.pkg');
  await rm(pkg, { force: true });
  await run('productbuild', ['--component', app, '/Applications', '--sign', installer, pkg]);
  await run('pkgutil', ['--check-signature', pkg]);
  console.log(`Ready for Transporter validation: ${pkg}\nUpload is a separate action.`);
}
