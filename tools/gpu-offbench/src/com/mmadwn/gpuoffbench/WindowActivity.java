package com.mmadwn.gpuoffbench;

import android.app.Activity;
import android.opengl.GLES20;
import android.opengl.GLSurfaceView;
import android.os.Bundle;
import android.util.Log;

import javax.microedition.khronos.egl.EGLConfig;
import javax.microedition.khronos.opengles.GL10;

/** Trivial windowed GL renderer: one clear per frame to measure display pacing. */
public class WindowActivity extends Activity {
    private static final String TAG = "GPUOFFBENCH";
    private GLSurfaceView view;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        final int fpsCap = getIntent().getIntExtra("fps", 0);
        view = new GLSurfaceView(this);
        view.setEGLContextClientVersion(3);
        view.setRenderer(new GLSurfaceView.Renderer() {
            private long frames = 0;
            private long last = System.nanoTime();

            @Override
            public void onSurfaceCreated(GL10 gl, EGLConfig config) {}

            @Override
            public void onSurfaceChanged(GL10 gl, int width, int height) {
                GLES20.glViewport(0, 0, width, height);
            }

            private long nextTarget = 0;

            @Override
            public void onDrawFrame(GL10 gl) {
                GLES20.glClearColor(1f, 0f, 0f, 1f);
                GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT);
                if (fpsCap > 0) {
                    long now = System.nanoTime();
                    long period = 1_000_000_000L / fpsCap;
                    if (nextTarget == 0) nextTarget = now + period;
                    long sleep = nextTarget - now;
                    if (sleep > 0) {
                        try {
                            Thread.sleep(sleep / 1_000_000L, (int) (sleep % 1_000_000L));
                        } catch (InterruptedException ignored) {
                        }
                    }
                    nextTarget += period;
                    if (nextTarget < System.nanoTime()) nextTarget = System.nanoTime() + period;
                }
                frames++;
                long now = System.nanoTime();
                if (now - last > 1_000_000_000L) {
                    Log.i(TAG, String.format("window fps=%.1f", frames * 1e9 / (now - last)));
                    frames = 0;
                    last = now;
                }
            }
        });
        view.setRenderMode(GLSurfaceView.RENDERMODE_CONTINUOUSLY);
        setContentView(view);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (view != null) view.onResume();
    }

    @Override
    protected void onPause() {
        if (view != null) view.onPause();
        super.onPause();
    }
}
