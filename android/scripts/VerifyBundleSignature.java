import java.io.OutputStream;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.HexFormat;
import java.util.jar.JarFile;

/** Verify every non-signature AAB entry and the expected production signer. */
public class VerifyBundleSignature {
    public static void main(String[] args) throws Exception {
        var expected = "a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e";
        int count = 0;
        try (var archive = new JarFile(Path.of(args[0]).toFile(), true)) {
            var entries = archive.entries();
            while (entries.hasMoreElements()) {
                var entry = entries.nextElement();
                if (entry.isDirectory()) continue;
                var name = entry.getName();
                if (name.matches("META-INF/(MANIFEST\\.MF|[^/]+\\.(SF|RSA|DSA|EC)|SIG-[^/]+)")) continue;
                try (var stream = archive.getInputStream(entry)) { stream.transferTo(OutputStream.nullOutputStream()); }
                var signers = entry.getCodeSigners();
                if (signers == null || signers.length != 1) throw new SecurityException("Unsigned/unexpected signers: " + name);
                var certificate = signers[0].getSignerCertPath().getCertificates().get(0);
                var digest = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(certificate.getEncoded()));
                if (!expected.equals(digest)) throw new SecurityException("Wrong certificate");
                count++;
            }
        }
        if (count == 0) throw new SecurityException("Empty bundle");
        System.out.println("PASS: " + count + " payload entries signed by the existing iDrug key");
    }
}
