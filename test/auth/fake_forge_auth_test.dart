import 'package:flutter_test/flutter_test.dart';
import 'package:forge_core/forge_core.dart';
import 'package:forge_core/testing.dart';

void main() {
  const tim = ForgeSession(userId: 'u1', email: 'tim@example.com');

  test('changes replays the current state, then every emit', () async {
    final auth = FakeForgeAuth();
    addTearDown(auth.dispose);
    final seen = <ForgeAuthState>[];
    final sub = auth.changes.listen(seen.add);
    await pumpEventQueue();
    auth.signIn(tim);
    auth.startPasswordRecovery(tim);
    await auth.signOut(everywhere: true);
    await pumpEventQueue();
    await sub.cancel();

    expect(seen.map((s) => s.event), [
      ForgeAuthEvent.initial,
      ForgeAuthEvent.signedIn,
      ForgeAuthEvent.passwordRecovery,
      ForgeAuthEvent.signedOut,
    ]);
    expect(seen[1].session, tim);
    expect(seen[2].isPasswordRecovery, isTrue);
    expect(auth.current.isSignedIn, isFalse);
    expect(auth.signOutCalls, [true]);
  });

  test('signInWithGoogle follows the scripted result', () async {
    final auth = FakeForgeAuth();
    addTearDown(auth.dispose);
    expect(await auth.signInWithGoogle(), isA<ForgeAuthSuccess>());
    expect(auth.current.session, FakeForgeAuth.fakeSession);
    expect(auth.googleSignIns, 1);
    auth.googleResult = const ForgeAuthCancelled();
    expect(await auth.signInWithGoogle(), const ForgeAuthCancelled());
    expect(auth.googleSignIns, 2);
    expect(auth.current.session, FakeForgeAuth.fakeSession); // unchanged
  });

  test('signInWithApple follows the scripted result', () async {
    final auth = FakeForgeAuth();
    addTearDown(auth.dispose);
    expect(await auth.signInWithApple(), isA<ForgeAuthSuccess>());
    expect(auth.current.session, FakeForgeAuth.fakeSession);
    expect(auth.appleSignIns, 1);
    await auth.signOut();
    auth.appleResult = const ForgeAuthFailure(
      ForgeAuthError.misconfigured,
      'off',
    );
    expect(
      ((await auth.signInWithApple()) as ForgeAuthFailure).error,
      ForgeAuthError.misconfigured,
    );
    expect(auth.appleSignIns, 2);
    expect(auth.current.isSignedIn, isFalse);
  });

  test('linkApple adds an Apple identity, or follows the script', () async {
    final auth = FakeForgeAuth();
    addTearDown(auth.dispose);
    expect(
      ((await auth.linkApple()) as ForgeAuthFailure).error,
      ForgeAuthError.sessionMissing,
    );
    auth.signIn(tim);
    final linked = await auth.linkApple();
    final session = (linked as ForgeAuthSuccess).session;
    expect(session.has(ForgeIdentityProvider.apple), isTrue);
    expect(session.identities.single.identityId, 'fake-apple-link');
    expect(auth.current.event, ForgeAuthEvent.userUpdated);
    auth.linkAppleResult = const ForgeAuthCancelled();
    expect(await auth.linkApple(), const ForgeAuthCancelled());
    expect(auth.linkAppleCalls, 3);
    expect(auth.linkGoogleCalls, 0);
  });

  test('email flows record calls and follow their scripted results', () async {
    final auth = FakeForgeAuth();
    addTearDown(auth.dispose);
    expect(
      await auth.signUpWithEmail('a@b.co', 'hunter22'),
      const ForgeAuthEmailSent('a@b.co', ForgeMailPurpose.confirmation),
    );
    expect(auth.current.isSignedIn, isFalse);
    expect(
      await auth.sendPasswordReset('a@b.co'),
      const ForgeAuthEmailSent('a@b.co', ForgeMailPurpose.passwordReset),
    );
    expect(await auth.resendConfirmation('a@b.co'), isA<ForgeAuthEmailSent>());
    auth.signInResult = const ForgeAuthFailure(
      ForgeAuthError.invalidCredentials,
      'nope',
    );
    expect(
      await auth.signInWithEmail('a@b.co', 'wrong'),
      isA<ForgeAuthFailure>(),
    );
    auth.signInResult = const ForgeAuthSuccess(FakeForgeAuth.fakeSession);
    expect(
      await auth.signInWithEmail('a@b.co', 'right'),
      isA<ForgeAuthSuccess>(),
    );
    expect(auth.current.isSignedIn, isTrue);
    expect(await auth.updatePassword('newpassword1'), isA<ForgeAuthSuccess>());
    expect(auth.signUps, [('a@b.co', 'hunter22')]);
    expect(auth.signIns, [('a@b.co', 'wrong'), ('a@b.co', 'right')]);
    expect(auth.resets, ['a@b.co']);
    expect(auth.resends, ['a@b.co']);
    expect(auth.passwordUpdates, ['newpassword1']);
  });

  test(
    'linking adds a Google identity; unlinking the last one is refused',
    () async {
      final auth = FakeForgeAuth();
      addTearDown(auth.dispose);
      expect(
        ((await auth.linkGoogle()) as ForgeAuthFailure).error,
        ForgeAuthError.sessionMissing,
      );
      auth.signIn(
        const ForgeSession(
          userId: 'u1',
          email: 'tim@example.com',
          identities: [
            ForgeIdentity(
              id: 'tim@example.com',
              identityId: 'link-email',
              provider: ForgeIdentityProvider.email,
            ),
          ],
        ),
      );
      final linked = await auth.linkGoogle();
      expect(
        (linked as ForgeAuthSuccess).session.has(ForgeIdentityProvider.google),
        isTrue,
      );
      expect(auth.current.event, ForgeAuthEvent.userUpdated);
      expect(auth.linkGoogleCalls, 2); // the refused call counts too
      final google = auth.current.session!.identities.last;
      final unlinked = await auth.unlinkIdentity(google);
      expect((unlinked as ForgeAuthSuccess).session.identities, hasLength(1));
      final refused = await auth.unlinkIdentity(
        auth.current.session!.identities.single,
      );
      expect(
        (refused as ForgeAuthFailure).error,
        ForgeAuthError.lastSignInMethod,
      );
      expect(auth.unlinks, hasLength(2));
      expect(await auth.setPassword('newpassword1'), isA<ForgeAuthSuccess>());
    },
  );

  test('a late listener gets the signed-in state first', () async {
    final auth = FakeForgeAuth(
      initial: const ForgeAuthState(
        event: ForgeAuthEvent.initial,
        session: tim,
      ),
    );
    addTearDown(auth.dispose);
    expect((await auth.changes.first).session, tim);
    expect(auth.current.isSignedIn, isTrue);
  });

  test('handleLink signs in, recovers or fails as scripted', () async {
    final fake = FakeForgeAuth();
    addTearDown(fake.dispose);
    final states = <ForgeAuthState>[];
    final sub = fake.changes.skip(1).listen(states.add);
    addTearDown(sub.cancel);
    // The async* stream reaches the controller one microtask later.
    await Future<void>.delayed(Duration.zero);
    const base = 'https://example.com/apps/demo/auth/';

    expect(await fake.handleLink(Uri.parse('$base?code=abc')), isNull);
    expect(fake.links, [Uri.parse('$base?code=abc')]);

    var result = await fake.handleLink(
      Uri.parse('$base?token_hash=t1&type=signup'),
    );
    expect(result, const ForgeAuthSuccess(FakeForgeAuth.fakeSession));
    expect(fake.current.isSignedIn, isTrue);

    result = await fake.handleLink(
      Uri.parse('$base?token_hash=t2&type=recovery'),
    );
    expect(result, isA<ForgeAuthSuccess>());

    fake.linkResult = const ForgeAuthFailure(
      ForgeAuthError.linkExpired,
      'expired',
    );
    result = await fake.handleLink(
      Uri.parse('$base?token_hash=t3&type=signup'),
    );
    expect((result as ForgeAuthFailure).error, ForgeAuthError.linkExpired);
    expect(fake.links.length, 4);

    await Future<void>.delayed(Duration.zero);
    expect(states.map((s) => s.event), [
      ForgeAuthEvent.signedIn,
      ForgeAuthEvent.passwordRecovery,
      ForgeAuthEvent.mailLinkFailed,
    ]);
    expect(states.last.error, ForgeAuthError.linkExpired);
    expect(states.last.session, FakeForgeAuth.fakeSession);
  });
}
