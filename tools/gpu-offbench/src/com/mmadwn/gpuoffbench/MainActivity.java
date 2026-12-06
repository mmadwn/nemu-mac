package com.mmadwn.gpuoffbench;

import android.app.Activity;
import android.opengl.EGL14;
import android.opengl.EGLConfig;
import android.opengl.EGLContext;
import android.opengl.EGLDisplay;
import android.opengl.EGLSurface;
import android.opengl.GLES30;
import android.os.Bundle;
import android.util.Log;
import android.view.Gravity;
import android.view.WindowManager;
import android.widget.TextView;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;

/** Offscreen GLES3 renderer: renders to an EGL pbuffer and syncs per frame. */
public class MainActivity extends Activity {
    private static final String TAG = "GPUOFFBENCH";
    private TextView status;
    private volatile boolean running = true;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        status = new TextView(this);
        status.setText("starting\u2026");
        status.setTextSize(16);
        status.setGravity(Gravity.START);
        setContentView(status);
        int w = getIntent().getIntExtra("width", 1280);
        int h = getIntent().getIntExtra("height", 720);
        int steps = getIntent().getIntExtra("steps", 128);
        int seconds = getIntent().getIntExtra("seconds", 0);
        String requestedSync = getIntent().getStringExtra("sync");
        final String syncMode = requestedSync == null ? "fence" : requestedSync;
        String requestedMode = getIntent().getStringExtra("mode");
        final String mode = requestedMode == null ? "shader" : requestedMode;
        final int draws = getIntent().getIntExtra("draws", 500);
        new Thread(() -> benchmark(w, h, steps, seconds, syncMode, mode, draws), "glbench").start();
    }

    private void ui(String text) {
        runOnUiThread(() -> status.setText(text));
    }

    private static int shader(int type, String src) {
        int s = GLES30.glCreateShader(type);
        GLES30.glShaderSource(s, src);
        GLES30.glCompileShader(s);
        int[] ok = new int[1];
        GLES30.glGetShaderiv(s, GLES30.GL_COMPILE_STATUS, ok, 0);
        if (ok[0] == 0) throw new RuntimeException("shader: " + GLES30.glGetShaderInfoLog(s));
        return s;
    }

    private void benchmark(int w, int h, int steps, int seconds, String syncMode, String mode, int draws) {
        try {
            EGLDisplay dpy = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY);
            int[] version = new int[2];
            if (!EGL14.eglInitialize(dpy, version, 0, version, 1)) throw new RuntimeException("eglInitialize");
            int[] cfgAttrs = {
                    EGL14.EGL_RENDERABLE_TYPE, 0x40 /* EGL_OPENGL_ES3_BIT */,
                    EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT,
                    EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8,
                    EGL14.EGL_BLUE_SIZE, 8, EGL14.EGL_ALPHA_SIZE, 8,
                    EGL14.EGL_NONE
            };
            EGLConfig[] configs = new EGLConfig[1];
            int[] numConfigs = new int[1];
            if (!EGL14.eglChooseConfig(dpy, cfgAttrs, 0, configs, 0, 1, numConfigs, 0) || numConfigs[0] == 0)
                throw new RuntimeException("eglChooseConfig");
            int[] ctxAttrs = {EGL14.EGL_CONTEXT_CLIENT_VERSION, 3, EGL14.EGL_NONE};
            EGLContext ctx = EGL14.eglCreateContext(dpy, configs[0], EGL14.EGL_NO_CONTEXT, ctxAttrs, 0);
            int[] pbAttrs = {EGL14.EGL_WIDTH, w, EGL14.EGL_HEIGHT, h, EGL14.EGL_NONE};
            EGLSurface surf = EGL14.eglCreatePbufferSurface(dpy, configs[0], pbAttrs, 0);
            if (!EGL14.eglMakeCurrent(dpy, surf, surf, ctx)) throw new RuntimeException("eglMakeCurrent");

            String renderer = GLES30.glGetString(GLES30.GL_RENDERER);
            String glVersion = GLES30.glGetString(GLES30.GL_VERSION);
            Log.i(TAG, "renderer=" + renderer + " version=" + glVersion);

            if (mode.equals("draws")) {
                drawsBench(w, h, draws, seconds);
                return;
            }

            String vs = "#version 300 es\n"
                    + "in vec2 p; void main(){ gl_Position = vec4(p, 0.0, 1.0); }";
            String fs = "#version 300 es\n"
                    + "precision highp float;\n"
                    + "uniform vec2 R; uniform float T; uniform int STEPS; out vec4 O;\n"
                    + "mat2 rot(float a){ float s=sin(a), c=cos(a); return mat2(c,-s,s,c); }\n"
                    + "float sdBox(vec3 p, vec3 b){ vec3 q=abs(p)-b; return length(max(q,0.0))+min(max(q.x,max(q.y,q.z)),0.0); }\n"
                    + "float map(vec3 p){\n"
                    + "  float t=length(p)-1.0;\n"
                    + "  vec3 q=p; q.xz*=rot(T*0.3);\n"
                    + "  float a=sdBox(q-vec3(1.5,0.0,0.0), vec3(0.4))*0.8;\n"
                    + "  float b=length(p-vec3(-1.2,0.3*sin(T),0.0))-0.5;\n"
                    + "  p.xz*=rot(-T*0.5);\n"
                    + "  float d=length(vec3(p.x,p.y*1.4,p.z))-0.55;\n"
                    + "  return min(min(t,a), min(b,d))*0.5;\n"
                    + "}\n"
                    + "vec3 nrm(vec3 p){ vec2 e=vec2(0.001,0.0); return normalize(vec3(map(p+e.xyy)-map(p-e.xyy), map(p+e.yxy)-map(p-e.yxy), map(p+e.yyx)-map(p-e.yyx))); }\n"
                    + "void main(){\n"
                    + "  vec2 uv=(gl_FragCoord.xy*2.0-R)/R.y;\n"
                    + "  vec3 ro=vec3(0.0,0.0,-4.0), rd=normalize(vec3(uv,1.5));\n"
                    + "  float t=0.0, m=1e9;\n"
                    + "  for(int i=0;i<STEPS;i++){ vec3 p=ro+rd*t; float d=max(map(p),0.001); t+=d; if(t>20.0){ t=20.0; } }\n"
                    + "  vec3 col=vec3(0.02,0.03,0.05);\n"
                    + "  m=t; if(m<1e8){ vec3 p=ro+rd*m; vec3 n=nrm(p); float dif=max(dot(n,normalize(vec3(0.6,0.8,-0.4))),0.0); col=vec3(0.1,0.4,0.9)*dif+vec3(0.2)*pow(1.0-dot(n,-rd),3.0); }\n"
                    + "  col+=vec3(0.4,0.2,0.6)*0.02*float(STEPS)/64.0;\n"
                    + "  O=vec4(pow(col,vec3(0.8)),1.0);\n"
                    + "}";

            int prog = GLES30.glCreateProgram();
            GLES30.glAttachShader(prog, shader(GLES30.GL_VERTEX_SHADER, vs));
            GLES30.glAttachShader(prog, shader(GLES30.GL_FRAGMENT_SHADER, fs));
            GLES30.glLinkProgram(prog);
            int[] link = new int[1];
            GLES30.glGetProgramiv(prog, GLES30.GL_LINK_STATUS, link, 0);
            if (link[0] == 0) throw new RuntimeException("link: " + GLES30.glGetProgramInfoLog(prog));
            GLES30.glUseProgram(prog);

            float[] verts = {-1f, -1f, 3f, -1f, -1f, 3f};
            FloatBuffer vb = ByteBuffer.allocateDirect(verts.length * 4).order(ByteOrder.nativeOrder()).asFloatBuffer();
            vb.put(verts).position(0);
            int[] bufs = new int[1];
            GLES30.glGenBuffers(1, bufs, 0);
            GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, bufs[0]);
            GLES30.glBufferData(GLES30.GL_ARRAY_BUFFER, verts.length * 4, vb, GLES30.GL_STATIC_DRAW);

            int loc = GLES30.glGetAttribLocation(prog, "p");
            GLES30.glEnableVertexAttribArray(loc);
            GLES30.glVertexAttribPointer(loc, 2, GLES30.GL_FLOAT, false, 0, 0);
            int uR = GLES30.glGetUniformLocation(prog, "R");
            int uT = GLES30.glGetUniformLocation(prog, "T");
            int uS = GLES30.glGetUniformLocation(prog, "STEPS");
            GLES30.glUniform1i(uS, steps);
            GLES30.glUniform2f(uR, w, h);

            ByteBuffer pixel = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder());
            long start = System.nanoTime();
            long last = start;
            int frames = 0;
            while (running) {
                GLES30.glViewport(0, 0, w, h);
                GLES30.glUniform1f(uT, (System.nanoTime() - start) / 1e9f);
                GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 3);
                if (syncMode.equals("finish")) {
                    GLES30.glFinish();
                } else if (syncMode.equals("read1")) {
                    GLES30.glReadPixels(0, 0, 1, 1, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, pixel);
                } else if (syncMode.equals("readfull")) {
                    ByteBuffer full = ByteBuffer.allocateDirect(w * h * 4).order(ByteOrder.nativeOrder());
                    GLES30.glReadPixels(0, 0, w, h, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, full);
                } else {
                    long fence = GLES30.glFenceSync(GLES30.GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
                    GLES30.glFlush();
                    int res = GLES30.glClientWaitSync(fence, GLES30.GL_SYNC_FLUSH_COMMANDS_BIT, 1_000_000_000L);
                    GLES30.glDeleteSync(fence);
                    if (res == GLES30.GL_TIMEOUT_EXPIRED) Log.w(TAG, "fence timeout");
                }
                frames++;
                long now = System.nanoTime();
                if (now - last >= 1_000_000_000L) {
                    double fps = frames * 1e9 / (now - last);
                    String line = String.format("fps=%.1f frame_ms=%.2f steps=%d %dx%d sync=%s", fps, 1000.0 / fps, steps, w, h, syncMode);
                    Log.i(TAG, line);
                    ui(line);
                    frames = 0;
                    last = now;
                    if (seconds > 0 && (now - start) / 1e9 >= seconds) break;
                }
            }
            Log.i(TAG, "done");
        } catch (Throwable t) {
            Log.e(TAG, "failed", t);
            ui("failed: " + t.getMessage());
        }
    }

    private void drawsBench(int w, int h, int draws, int seconds) {
        try {
            String vs = "#version 300 es\n"
                    + "in vec2 p; uniform vec2 uOffset; uniform float uScale;\n"
                    + "void main(){ gl_Position = vec4(p * uScale + uOffset, 0.0, 1.0); }";
            String fs = "#version 300 es\n"
                    + "precision mediump float; uniform vec4 uColor; out vec4 O;\n"
                    + "void main(){ O = uColor; }";
            int prog = GLES30.glCreateProgram();
            GLES30.glAttachShader(prog, shader(GLES30.GL_VERTEX_SHADER, vs));
            GLES30.glAttachShader(prog, shader(GLES30.GL_FRAGMENT_SHADER, fs));
            GLES30.glLinkProgram(prog);
            int[] link = new int[1];
            GLES30.glGetProgramiv(prog, GLES30.GL_LINK_STATUS, link, 0);
            if (link[0] == 0) throw new RuntimeException("link: " + GLES30.glGetProgramInfoLog(prog));
            GLES30.glUseProgram(prog);

            float[] verts = {-1f, -1f, 1f, -1f, -1f, 1f, -1f, 1f, 1f, -1f, 1f, 1f};
            FloatBuffer vb = ByteBuffer.allocateDirect(verts.length * 4).order(ByteOrder.nativeOrder()).asFloatBuffer();
            vb.put(verts).position(0);
            int[] bufs = new int[1];
            GLES30.glGenBuffers(1, bufs, 0);
            GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, bufs[0]);
            GLES30.glBufferData(GLES30.GL_ARRAY_BUFFER, verts.length * 4, vb, GLES30.GL_STATIC_DRAW);
            int loc = GLES30.glGetAttribLocation(prog, "p");
            GLES30.glEnableVertexAttribArray(loc);
            GLES30.glVertexAttribPointer(loc, 2, GLES30.GL_FLOAT, false, 0, 0);

            int uOffset = GLES30.glGetUniformLocation(prog, "uOffset");
            int uScale = GLES30.glGetUniformLocation(prog, "uScale");
            int uColor = GLES30.glGetUniformLocation(prog, "uColor");
            GLES30.glUniform1f(uScale, 0.018f);

            float[] off = new float[draws * 2];
            for (int i = 0; i < draws; i++) {
                float a = i * 2.399963f;
                float r = 0.02f + 0.95f * (float) Math.sqrt((i + 0.5) / draws);
                off[i * 2] = (float) Math.cos(a) * r;
                off[i * 2 + 1] = (float) Math.sin(a) * r;
            }

            ByteBuffer pixel = ByteBuffer.allocateDirect(4).order(ByteOrder.nativeOrder());
            long start = System.nanoTime();
            long last = start;
            long submitNs = 0;
            int frames = 0;
            while (running) {
                long t0 = System.nanoTime();
                for (int i = 0; i < draws; i++) {
                    GLES30.glUniform2f(uOffset, off[i * 2], off[i * 2 + 1]);
                    GLES30.glUniform4f(uColor, 0.2f + 0.8f * (i % 7) / 7f, 0.5f, 0.9f, 1f);
                    GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, 6);
                }
                long t1 = System.nanoTime();
                GLES30.glReadPixels(0, 0, 1, 1, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, pixel);
                long t2 = System.nanoTime();
                submitNs += (t1 - t0);
                frames++;
                if (t2 - last >= 1_000_000_000L) {
                    double fps = frames * 1e9 / (t2 - last);
                    double submitMs = submitNs / 1e6 / frames;
                    double frameMs = 1000.0 / fps;
                    String line = String.format("mode=draws n=%d fps=%.1f frame_ms=%.2f submit_ms=%.2f sync_ms=%.2f %dx%d",
                            draws, fps, frameMs, submitMs, Math.max(0, frameMs - submitMs), w, h);
                    Log.i(TAG, line);
                    ui(line);
                    frames = 0;
                    submitNs = 0;
                    last = t2;
                    if (seconds > 0 && (t2 - start) / 1e9 >= seconds) break;
                }
            }
            Log.i(TAG, "done");
        } catch (Throwable t) {
            Log.e(TAG, "failed", t);
            ui("failed: " + t.getMessage());
        }
    }

    @Override
    protected void onDestroy() {
        running = false;
        super.onDestroy();
    }
}
