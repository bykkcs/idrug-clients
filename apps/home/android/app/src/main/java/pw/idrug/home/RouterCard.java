package pw.idrug.home;

import android.animation.ValueAnimator;
import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.LinearGradient;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.RadialGradient;
import android.graphics.Shader;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.view.Gravity;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.animation.PathInterpolator;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

/** One accessible action. The one-shot reveal never waits for a network request. */
@android.annotation.SuppressLint("ViewConstructor") // Created only in code with its click action.
final class RouterCard extends LinearLayout {
    private static final int BRAND = 0xffdce2ff;
    private final Photo photo;
    private final boolean reveal;

    RouterCard(Context context, String model, int artwork, String detail, String action, boolean reveal, Runnable open) {
        super(context);
        this.reveal = reveal;
        setOrientation(VERTICAL);
        setBackground(round(0xff233766, 24));
        setClipToOutline(true);
        setForeground(new RippleDrawable(ColorStateList.valueOf(0x33dce2ff), null, round(Color.WHITE, 24)));
        setOnClickListener(v -> open.run());
        setFocusable(true);
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        setContentDescription(model + ", " + detail + ", " + action);

        LinearLayout body = new LinearLayout(context);
        body.setOrientation(VERTICAL);
        body.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
        addView(body, new LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT));

        TextView name = label(model, 22, Color.WHITE, true);
        name.setLetterSpacing(-0.02f);
        name.setGravity(Gravity.CENTER_HORIZONTAL);
        name.setPadding(dp(16), dp(20), dp(16), dp(5));
        body.addView(name);
        TextView hint = label(detail, 14, 0xffdfe2f9, false);
        hint.setGravity(Gravity.CENTER_HORIZONTAL);
        hint.setPadding(dp(12), 0, dp(12), 0);
        body.addView(hint);

        photo = new Photo(context,artwork);
        int height = getResources().getConfiguration().screenHeightDp < 730 ? 134 : 173;
        body.addView(photo, new LayoutParams(LayoutParams.MATCH_PARENT, dp(height)));

        TextView button = label(action, 16, 0xff233766, true);
        button.setGravity(Gravity.CENTER);
        button.setMinHeight(dp(50));
        button.setPadding(dp(12), dp(10), dp(12), dp(10));
        button.setBackground(round(BRAND, 25));
        button.setOnClickListener(v -> performClick());
        button.setFocusable(false);
        LayoutParams params = new LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT);
        params.setMargins(dp(16), dp(10), dp(16), dp(16));
        body.addView(button, params);
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }

    private GradientDrawable round(int color, int radius) {
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(color);
        bg.setCornerRadius(dp(radius));
        return bg;
    }

    private TextView label(String value, int size, int color, boolean medium) {
        TextView label = new TextView(getContext());
        label.setText(value);
        label.setTextColor(color);
        label.setTextSize(size);
        if (medium) label.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        label.setIncludeFontPadding(false);
        return label;
    }

    @Override public void onInitializeAccessibilityNodeInfo(AccessibilityNodeInfo info) {
        super.onInitializeAccessibilityNodeInfo(info);
        info.setClassName(Button.class.getName());
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        if (reveal && ValueAnimator.areAnimatorsEnabled()) photo.appear();
    }

    // The catalog photo is packaged locally. The rings and the shadow are drawn
    // behind it at the current display density, without a looping animation.
    private static final class Photo extends androidx.appcompat.widget.AppCompatImageView {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path corners = new Path();
        private RadialGradient light;
        private LinearGradient fade;
        private final RadialGradient shade = new RadialGradient(0, 0, 1,
                0xa6060d21, 0x00060d21, Shader.TileMode.CLAMP);
        private ValueAnimator animator;
        private float fraction = 1;

        Photo(Context context,int artwork) {
            super(context);
            setImageResource(artwork);
            setScaleType(ScaleType.FIT_CENTER);
            setPadding(0, Math.round(14 * getResources().getDisplayMetrics().density), 0, 0);
        }

        void appear() {
            fraction = 0;
            animator = ValueAnimator.ofFloat(0, 1);
            animator.setDuration(670);
            animator.setInterpolator(new PathInterpolator(.2f, .8f, .2f, 1));
            animator.addUpdateListener(a -> {
                fraction = (float) a.getAnimatedValue();
                invalidate();
            });
            animator.start();
        }

        @Override protected void onDetachedFromWindow() {
            if (animator != null) animator.cancel();
            fraction = 1;
            super.onDetachedFromWindow();
        }

        @Override protected void onSizeChanged(int w, int h, int oldW, int oldH) {
            super.onSizeChanged(w, h, oldW, oldH);
            if (h == 0) return;
            float radius = 30 * getResources().getDisplayMetrics().density;
            corners.reset();
            corners.addRoundRect(0, 0, w, h + radius, radius, radius, Path.Direction.CW);
            light = new RadialGradient(w / 2f, h * .54f, h * .80f,
                    0xff53669b, 0xff233766, Shader.TileMode.CLAMP);
            fade = new LinearGradient(0, 0, 0, h,
                    new int[]{0xff233766, 0x00233766, 0x00233766, 0xff233766},
                    new float[]{0, .22f, .69f, 1}, Shader.TileMode.CLAMP);
        }

        @Override protected void onDraw(Canvas canvas) {
            float w = getWidth(), h = getHeight(), x = w / 2, y = h * .56f;
            canvas.save();
            if (!canvas.isHardwareAccelerated()) canvas.clipPath(corners);
            paint.setStyle(Paint.Style.FILL);
            paint.setShader(light);
            canvas.drawRect(0, 0, w, h, paint);
            paint.setShader(null);
            float density = getResources().getDisplayMetrics().density;
            paint.setStrokeWidth(density * .85f);
            paint.setStyle(Paint.Style.STROKE);
            for (int i = 0; i < 4; i++) {
                paint.setColor(0x00dce2ff | ((54 - i * 11) << 24));
                canvas.drawCircle(x, y, h * (.35f + .132f * i) * (.8f + .2f * fraction), paint);
            }
            paint.setStyle(Paint.Style.FILL);
            paint.setAlpha(255);
            paint.setShader(fade);
            canvas.drawRect(0, 0, w, h, paint);
            canvas.save();
            canvas.translate(x, h * .917f);
            canvas.scale(h * .42f, h * .065f);
            paint.setShader(shade);
            paint.setAlpha(255);
            canvas.drawCircle(0, 0, 1, paint);
            paint.setShader(null);
            canvas.restore();
            canvas.save();
            canvas.translate(0, h * .19f * (1 - fraction));
            float scale = .68f + fraction * .32f;
            canvas.scale(scale, scale, x, y);
            if (fraction < 1) canvas.saveLayerAlpha(0, 0, w, h, Math.round(255 * fraction));
            super.onDraw(canvas);
            if (fraction < 1) canvas.restore();
            canvas.restore();
            canvas.restore();
        }
    }
}
