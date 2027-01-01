package pw.idrug.home;

import static org.junit.Assert.*;
import static org.robolectric.Shadows.shadowOf;

import android.content.DialogInterface;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Rect;
import android.os.Looper;
import android.text.Layout;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import androidx.appcompat.app.AlertDialog;
import androidx.core.view.ViewCompat;

import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.annotation.Config;
import org.robolectric.annotation.GraphicsMode;

import java.io.FileOutputStream;
import java.util.ArrayList;
import java.util.List;

@RunWith(RobolectricTestRunner.class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
public class AlertButtonsTest {
    @Test @Config(qualifiers="w320dp-h640dp-port-notnight-xhdpi")
    public void systemLightOnNarrowPhone() throws Exception { checkAlerts(false); }

    @Test @Config(qualifiers="w320dp-h640dp-port-night-xhdpi")
    public void systemDarkOnNarrowPhone() throws Exception { checkAlerts(true); }

    private void checkAlerts(boolean dark) throws Exception {
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity host = controller.get();
            assertEquals(!dark, host.getResources().getBoolean(R.bool.light));
            List<Integer> events = new ArrayList<>();
            DialogInterface.OnClickListener clicked = (dialog, id) -> events.add(id);
            for (String action : List.of("Инструкция Cudy", "Перейти к оплате", "Скачать", "Привязать", "Копировать")) {
                boolean instructions = action.equals("Инструкция Cudy");
                boolean key = action.equals("Копировать");
                var builder = new HomeAlert(host)
                        .setTitle(instructions ? "Cudy WR3000S v1" : key ? "Ключ владельца" : "Подтверждение")
                        .setMessage(instructions ? "Перед установкой сверьте ревизию роутера и подготовьте восстановление по кабелю."
                                : "Проверьте выбранное действие.")
                        .setNegativeButton(instructions ? "Назад" : key ? "Закрыть" : "Отмена", clicked)
                        .setPositiveButton(action, clicked);
                if (instructions) builder.setNeutralButton("Восстановление", clicked);
                AlertDialog dialog = key ? builder.create() : builder.show();
                try {
                    if (key) {
                        assertFalse(dialog.isShowing());
                        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
                        dialog.setOnDismissListener(ignored -> events.add(0));
                        dialog.show();
                        assertNotEquals(0, dialog.getWindow().getAttributes().flags & WindowManager.LayoutParams.FLAG_SECURE);
                    }
                    shadowOf(Looper.getMainLooper()).idle();
                    View decor = dialog.getWindow().getDecorView();
                    int width = host.getResources().getDisplayMetrics().widthPixels;
                    decor.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                            View.MeasureSpec.makeMeasureSpec(width * 2, View.MeasureSpec.AT_MOST));
                    decor.layout(0, 0, width, decor.getMeasuredHeight());
                    List<Rect> bounds = new ArrayList<>();
                    for (int id : new int[]{DialogInterface.BUTTON_POSITIVE, DialogInterface.BUTTON_NEGATIVE,
                            DialogInterface.BUTTON_NEUTRAL}) {
                        if (id == DialogInterface.BUTTON_NEUTRAL && !instructions) continue;
                        Button button = dialog.getButton(id);
                        assertTrue(button.isShown());
                        boolean primary = id == DialogInterface.BUTTON_POSITIVE;
                        var tint = ViewCompat.getBackgroundTintList(button);
                        assertNotNull(tint);
                        assertEquals(host.getColor(primary ? R.color.primary : R.color.accent), tint.getDefaultColor());
                        assertEquals(host.getColor(primary ? R.color.on_primary : R.color.on_accent), button.getCurrentTextColor());
                        assertTrue(button.getHeight() >= 48 * host.getResources().getDisplayMetrics().density);
                        Layout layout = button.getLayout();
                        assertTrue(layout.getLineCount() > 0);
                        for (int line = 0; line < layout.getLineCount(); line++) {
                            assertEquals(0, layout.getEllipsisCount(line));
                            assertTrue(button.getText().toString(), layout.getLineMax(line) <= layout.getWidth() + 1);
                        }
                        assertTrue(layout.getHeight() <= button.getHeight() - button.getCompoundPaddingTop()
                                - button.getCompoundPaddingBottom() + 1);
                        Rect hit = new Rect();
                        button.getHitRect(hit);
                        View bar = (View) button.getParent();
                        assertTrue(new Rect(0, 0, bar.getWidth(), bar.getHeight()).contains(hit));
                        for (Rect other : bounds) assertFalse(Rect.intersects(hit, other));
                        bounds.add(hit);
                    }
                    Rect positive = bounds.get(0), negative = bounds.get(1);
                    if (instructions || positive.top != negative.top) {
                        assertTrue(positive.bottom < negative.top);
                        View bar = (View) dialog.getButton(DialogInterface.BUTTON_POSITIVE).getParent();
                        int margin = Math.round(host.getResources().getDisplayMetrics().density * 4);
                        for (Rect hit : bounds) {
                            assertEquals(bar.getPaddingLeft() + margin, hit.left);
                            assertEquals(bar.getWidth() - bar.getPaddingRight() - margin, hit.right);
                        }
                        if (instructions) {
                            Rect neutral = bounds.get(2);
                            assertTrue(positive.bottom < neutral.top && neutral.bottom < negative.top);
                            preview(decor, dark);
                        }
                    } else assertTrue(negative.right < positive.left);
                    if (action.equals("Скачать")) assertEquals(positive.top, negative.top);
                    assertTrue(events.isEmpty());
                    int selected = instructions ? DialogInterface.BUTTON_NEUTRAL :
                            action.equals("Скачать") ? DialogInterface.BUTTON_NEGATIVE : DialogInterface.BUTTON_POSITIVE;
                    dialog.getButton(selected).performClick();
                    shadowOf(Looper.getMainLooper()).idle();
                    assertEquals(key ? List.of(selected, 0) : List.of(selected), events);
                    assertFalse(dialog.isShowing());
                    events.clear();
                } finally {
                    dialog.dismiss();
                }
            }
        }
    }

    private void preview(View view, boolean dark) throws Exception {
        String prefix = System.getenv("IDRUG_ALERT_PREVIEW");
        if (prefix == null || prefix.isEmpty()) return;
        Bitmap image = Bitmap.createBitmap(view.getWidth(), view.getHeight(), Bitmap.Config.ARGB_8888);
        view.draw(new Canvas(image));
        try (FileOutputStream stream = new FileOutputStream(prefix + (dark ? "dark" : "light") + ".png")) {
            assertTrue(image.compress(Bitmap.CompressFormat.PNG, 100, stream));
        } finally {
            image.recycle();
        }
    }
}
