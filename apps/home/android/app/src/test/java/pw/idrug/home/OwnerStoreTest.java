package pw.idrug.home;

import org.junit.Test;

import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Base64;
import java.util.HashSet;
import java.util.Set;

import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;

import static org.junit.Assert.assertArrayEquals;
import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNotEquals;
import static org.junit.Assert.assertThrows;
import static org.junit.Assert.assertTrue;

public class OwnerStoreTest {
    @Test
    public void generatedCodesAreCanonicalAndIndependentlyRandom() throws Exception {
        Set<String> digests = new HashSet<>();
        for (int i = 0; i < 32; i++) {
            byte[] raw = OwnerStore.generate();
            String code = OwnerStore.format(raw);
            assertTrue(code.matches("[A-Z2-7]{8}(-[A-Z2-7]{8}){3}"));
            assertArrayEquals(raw, code.replace("-", "").getBytes(StandardCharsets.US_ASCII));
            String digest = OwnerStore.digest(raw);
            assertTrue(digest.matches("[0-9a-f]{64}"));
            assertTrue(digests.add(digest));
        }
    }

    @Test
    public void matchesGoVerifierAndPythonOwnerFormat() throws Exception {
        // The public test vector in internal/owner/sessions_test.go.
        byte[] canonical = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".getBytes(StandardCharsets.US_ASCII);
        assertEquals("ABCDEFGH-IJKLMNOP-QRSTUVWX-YZ234567", OwnerStore.format(canonical));
        assertEquals("2fd67e69907bff621c0c4078b1aef595c8562a11f840dd0ec5c5d7c0a4e59331",
                OwnerStore.digest(canonical));
    }

    @Test
    public void encryptedEntryBelongsToOneRouter() throws Exception {
        KeyGenerator generator = KeyGenerator.getInstance("AES");
        generator.init(256);
        SecretKey key = generator.generateKey();
        byte[] raw = OwnerStore.generate();
        String sealed = OwnerStore.seal(key, "router-a", raw);
        assertNotEquals(sealed, OwnerStore.seal(key, "router-a", raw));
        assertArrayEquals(raw, OwnerStore.open(key, "router-a", sealed));
        assertThrows(GeneralSecurityException.class, () -> OwnerStore.open(key, "router-b", sealed));
        byte[] blob = Base64.getDecoder().decode(sealed);
        blob[blob.length - 1] ^= 1;
        String damaged = Base64.getEncoder().encodeToString(blob);
        assertThrows(GeneralSecurityException.class, () -> OwnerStore.open(key, "router-a", damaged));
    }
}
