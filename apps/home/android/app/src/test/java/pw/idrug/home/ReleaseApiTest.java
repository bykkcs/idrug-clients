package pw.idrug.home;

import static org.junit.Assert.*;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.json.JSONObject;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;

@RunWith(RobolectricTestRunner.class)
public class ReleaseApiTest {
    private static final String STOCK = ReleaseApi.BOARD;
    private static final Map<String,String> NAMES = Map.of("ipk","home.ipk","apk","home.apk",
            "pem","idrug-home.pem","firmware",ReleaseApi.FIRMWARE);
    private final List<String> reads = new ArrayList<>();
    private String bad = "";

    private static byte[] bytes(String s) { return s.getBytes(StandardCharsets.UTF_8); }
    private ReleaseApi manifest(String board, String pinOverride) throws Exception {
        JSONObject artifacts = new JSONObject();
        for (String id : NAMES.keySet()) {
            String name = NAMES.get(id);
            artifacts.put(id,new JSONObject().put("file",name).put("size",bytes(name).length)
                    .put("sha256",ReleaseApi.sha(bytes(name))));
        }
        byte[] manifest = bytes(new JSONObject().put("artifacts",artifacts).put("schema",1)
                .put("version",ReleaseApi.VERSION).put("board",board).put("arch","aarch64_cortex-a53").toString());
        return new ReleaseApi(pinOverride == null ? ReleaseApi.sha(manifest) : pinOverride,
                (file,limit) -> {
                    reads.add(file);
                    if ("manifest.json".equals(file)) return manifest;
                    return bytes(bad.equals(file) ? file.toUpperCase(java.util.Locale.ROOT) : file);
                });
    }

    @Test public void fetchOnlyTheSelectedPackageAndVerifyEveryByte() throws Exception {
        ReleaseApi api = manifest(STOCK,null);
        assertArrayEquals(bytes("home.ipk"),api.packages(STOCK,"opkg").pkg());
        assertEquals(List.of("manifest.json","home.ipk"),reads);
        reads.clear();
        assertArrayEquals(bytes("idrug-home.pem"),api.packages(STOCK+"-ubootmod","apk").key());
        assertEquals(List.of("home.apk","idrug-home.pem"),reads);
        assertThrows(IOException.class, () -> api.firmware(STOCK+"-ubootmod"));
        assertArrayEquals(bytes(ReleaseApi.FIRMWARE),api.firmware(STOCK));
        assertThrows(IOException.class, () -> api.packages("other","opkg"));
        assertThrows(IOException.class, () -> api.packages(STOCK,"other"));
        for (String name : NAMES.values()) {
            bad = name;
            assertThrows(IOException.class, () -> {
                if (name.equals(ReleaseApi.FIRMWARE)) api.firmware(STOCK);
                else api.packages(STOCK,name.endsWith("ipk")?"opkg":"apk");
            });
        }
    }

    @Test public void refuseWrongPinBoardAndOversizedData() {
        assertThrows(IOException.class, () -> manifest(STOCK,"untrusted"));
        assertThrows(IOException.class, () -> manifest("other",null));
        assertEquals(List.of("manifest.json","manifest.json"),reads);
        assertThrows(IOException.class, () -> ReleaseApi.bounded(new ByteArrayInputStream(new byte[5000]),4999));
        assertThrows(IOException.class, () -> ReleaseApi.bounded(new ByteArrayInputStream(new byte[0]),1));
    }
}
