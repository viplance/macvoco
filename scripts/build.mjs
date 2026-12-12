import { root, identity, capture, run } from './common.mjs';

let identities = '';
try {
  identities = capture('security', ['find-identity', '-v', '-p', 'codesigning']);
} catch {
  identities = '';
}

const signing = identities.includes(identity) ? identity : '-';
if (signing === '-' && process.env.MACVOCO_ALLOW_ADHOC !== '1') {
  throw new Error(
    'Developer ID is unavailable. Build with access to the signing keychain to preserve macOS microphone, speech, and accessibility permissions. For an intentional unsigned development build, set MACVOCO_ALLOW_ADHOC=1; permissions can reset after every rebuild.'
  );
}

console.log(
  signing === '-'
    ? 'Explicit ad-hoc development build: macOS privacy permissions may reset after rebuilding.'
    : `Signing: ${signing}`
);

await run('xcodebuild', [
  '-project', 'MacVoco.xcodeproj',
  '-scheme', 'MacVoco',
  '-configuration', 'Release',
  '-derivedDataPath', root + 'build/DerivedData',
  'build',
  'SYMROOT=' + root + 'build',
  'CODE_SIGN_IDENTITY=' + signing,
  'CODE_SIGNING_REQUIRED=YES'
]);
