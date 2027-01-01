package pw.idrug.home;

import android.content.Context;
import org.junit.*;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;

import static org.junit.Assert.*;

@RunWith(RobolectricTestRunner.class)
public class OwnerCatalogModeTest {
    private final Context context=RuntimeEnvironment.getApplication();
    private final String fp="test-router-fingerprint";
    @Before @After public void clear() { context.getSharedPreferences("owners-v1",0).edit().clear().commit(); }
    @Test public void oldCudyRecordsRemainUsableAndBenchIsSeparate() {
        var prefs=context.getSharedPreferences("owners-v1",0);
        prefs.edit().putString("latest",fp).putString("host.key."+fp,"192.168.3.1")
                .putString("tls.key."+fp,"fixture-cert").commit();
        OwnerStore owners=new OwnerStore(context);
        assertTrue(owners.canOpen(fp,false));
        assertNull(owners.board(fp));
        assertEquals("192.168.3.1",owners.host(fp));
        assertEquals("fixture-cert",owners.tls(fp));
        prefs.edit().putString("board.key."+fp,"tplink,archer-ax80-v1-eu").putBoolean("image.key."+fp,true).commit();
        assertFalse(owners.canOpen(fp,false));
        assertTrue(owners.canOpen(fp,true));
        prefs.edit().putString("board.key."+fp,"unknown,board").commit();
        assertFalse(owners.canOpen(fp,true));
        prefs.edit().putString("board.key."+fp,"cudy,wr3000s-v1-ubootmod").putBoolean("image.key."+fp,false).commit();
        assertTrue(owners.canOpen(fp,false));
    }
}
