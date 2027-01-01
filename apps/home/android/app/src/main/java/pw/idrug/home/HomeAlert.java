package pw.idrug.home;

import android.content.Context;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;

import androidx.appcompat.app.AlertDialog;
import com.google.android.material.dialog.MaterialAlertDialogBuilder;

/** Preserve Material's dialog, themed buttons and listeners. Only change their placement. */
final class HomeAlert extends MaterialAlertDialogBuilder {
    HomeAlert(Context context) { super(context); }

    @Override public AlertDialog create() {
        AlertDialog dialog = super.create();
        // Inflate before show(), without attaching the window or installing an onShow listener.
        dialog.create();
        Button primary = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        if (primary == null || !(primary.getParent() instanceof LinearLayout bar)
                || !(bar.getParent() instanceof ScrollView panel)) return dialog;
        Actions actions = new Actions(bar.getContext());
        actions.setPadding(bar.getPaddingLeft(), bar.getPaddingTop(), bar.getPaddingRight(), bar.getPaddingBottom());
        // Keep one action accessible if a long message competes for vertical space.
        actions.setMinimumHeight(bar.getPaddingTop() + primary.getMinimumHeight() + bar.getPaddingBottom());
        for (int id : new int[]{AlertDialog.BUTTON_POSITIVE, AlertDialog.BUTTON_NEUTRAL, AlertDialog.BUTTON_NEGATIVE}) {
            Button button = dialog.getButton(id);
            if (button == null || button.getVisibility() == View.GONE) continue;
            bar.removeView(button);
            actions.addView(button);
        }
        panel.removeView(bar);
        panel.addView(actions, bar.getLayoutParams());
        return dialog;
    }

    private static final class Actions extends LinearLayout {
        Actions(Context context) {
            super(context);
            setOrientation(VERTICAL);
            setGravity(Gravity.CENTER_VERTICAL);
        }

        @Override protected void onMeasure(int widthSpec, int heightSpec) {
            int room = MeasureSpec.getSize(widthSpec) - getPaddingLeft() - getPaddingRight();
            if (getChildCount() == 2) {
                for (int i = 0; i < 2; i++) {
                    View button = getChildAt(i);
                    LayoutParams lp = (LayoutParams) button.getLayoutParams();
                    button.measure(MeasureSpec.UNSPECIFIED, MeasureSpec.UNSPECIFIED);
                    room -= button.getMeasuredWidth() + lp.getMarginStart() + lp.getMarginEnd();
                }
            }
            boolean row = getChildCount() == 2 && room >= 0;
            int order = row ? HORIZONTAL : VERTICAL;
            if (order != getOrientation()) {
                // In a row the positive action follows Back. In a column it comes first.
                bringChildToFront(getChildAt(0));
                setOrientation(order);
            }
            for (int i = 0; i < getChildCount(); i++) {
                LayoutParams lp = (LayoutParams) getChildAt(i).getLayoutParams();
                lp.width = row ? LayoutParams.WRAP_CONTENT : LayoutParams.MATCH_PARENT;
                lp.weight = row ? 1 : 0;
            }
            super.onMeasure(widthSpec, heightSpec);
        }
    }
}
