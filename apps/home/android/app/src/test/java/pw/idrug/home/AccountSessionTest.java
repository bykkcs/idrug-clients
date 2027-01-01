package pw.idrug.home;

import static org.junit.Assert.*;

import org.junit.Test;

import java.security.GeneralSecurityException;
import java.util.Base64;
import javax.crypto.spec.SecretKeySpec;

public class AccountSessionTest {
    @Test public void ciphertextIsRandomizedAuthenticatedAndBoundToKey() throws Exception {
        var key = new SecretKeySpec(new byte[32], "AES");
        String token = "fixture.payload.signature";
        String sealed = AccountSession.seal(key, token);
        assertNotEquals(sealed, AccountSession.seal(key, token));
        assertEquals(token, AccountSession.unseal(key, sealed));
        byte[] changed = Base64.getDecoder().decode(sealed);
        changed[changed.length - 1] ^= 1;
        assertThrows(GeneralSecurityException.class, () -> AccountSession.unseal(key,
                Base64.getEncoder().encodeToString(changed)));
        byte[] wrong = new byte[32];
        wrong[0] = 1;
        assertThrows(GeneralSecurityException.class, () -> AccountSession.unseal(new SecretKeySpec(wrong, "AES"), sealed));
    }

    @Test public void badTokenShapeIsNeverAcceptedForStorage() {
        assertFalse(AccountSession.valid(null));
        assertFalse(AccountSession.valid("malformed"));
        assertFalse(AccountSession.valid("bad.jwt.header\n"));
        assertFalse(AccountSession.valid("a.b." + "a".repeat(16500)));
        assertTrue(AccountSession.valid("token.valid_123.signature-01"));
    }
}
