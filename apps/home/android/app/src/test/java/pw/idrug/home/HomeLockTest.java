package pw.idrug.home;

import static org.junit.Assert.*;
import static org.robolectric.Shadows.shadowOf;
import android.content.Context;
import android.content.Intent;
import org.junit.After;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;

@RunWith(RobolectricTestRunner.class)
public class HomeLockTest {
    private final Context context=RuntimeEnvironment.getApplication();
    private void set(boolean value) {
        context.getSharedPreferences("local-protection",0).edit().putBoolean("enabled",value).commit();
    }
    @After public void clear(){set(false);}
    @Test public void coldStartStopsBeforeLoadingRouter() {
        set(true);
        try(var controller=Robolectric.buildActivity(MainActivity.class).create()){
            MainActivity a=controller.get();
            assertTrue(a.isFinishing());
            Intent intent=shadowOf(a).getNextStartedActivity();
            assertEquals(UnlockActivity.class.getName(),intent.getComponent().getClassName());
            assertTrue(intent.getBooleanExtra("restart",false));
            assertFalse(intent.hasExtra("router"));
        }
    }
    @Test public void unprotectedByDefaultAndRelocksAfterReturningFromBackground() {
        assertFalse(HomeLock.enabled(context));
        try(var controller=Robolectric.buildActivity(MainActivity.class).setup()){
            MainActivity a=controller.get();
            assertTrue(HomeLock.allowCreate(a));
            set(true);
            HomeLock.unlock(a);
            assertTrue(HomeLock.allowCreate(a));
            controller.pause().stop();
            assertEquals(0f,a.getWindow().getAttributes().alpha,0f);
            controller.start().resume();
            Intent intent=shadowOf(a).getNextStartedActivity();
            assertNotNull(intent);
            assertEquals(UnlockActivity.class.getName(),intent.getComponent().getClassName());
            assertFalse(intent.getBooleanExtra("restart",false));
        }
    }
}
