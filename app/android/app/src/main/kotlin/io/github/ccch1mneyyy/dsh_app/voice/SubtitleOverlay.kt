package io.github.ccch1mneyyy.dsh_app.voice

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.text.TextUtils
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView

/**
 * 小黄鱼的后台对话字幕：聊天式悬浮条。
 *
 * 两行、两条气泡：你说的话贴右边（蓝紫渐变），她说的话贴左边（深色 + 青色呼吸光）。
 * 都是最多两行、超出省略；新消息带弹入动画，她那条有呼吸发光和一道横向流光。
 * 不抢焦点、不挡触摸；退隐时整块窗口直接从系统里拆掉，不残留挡屏幕的区域。
 */
object SubtitleOverlay {
    private var window: WindowManager? = null
    private var root: FrameLayout? = null
    private var column: LinearLayout? = null
    private var userBubble: TextView? = null
    private var herBubble: TextView? = null
    private var herBackground: GradientDrawable? = null
    private var pulse: ValueAnimator? = null
    private var sweepAnim: ValueAnimator? = null
    private var sweep: View? = null

    private var lastUser = ""
    private var lastHer = ""

    private val main = Handler(Looper.getMainLooper())

    private fun dp(context: Context, value: Int): Int =
        TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value.toFloat(), context.resources.displayMetrics).toInt()

    /** 第一次显示时把窗和两条气泡建起来。 */
    private fun ensure(context: Context) {
        if (root != null) return
        val ctx = context.applicationContext
        runCatching {
            val user = bubble(ctx, user = true)
            val her = bubble(ctx, user = false)
            userBubble = user
            herBubble = her
            herBackground = her.background as GradientDrawable

            val userRow = FrameLayout(ctx).apply {
                addView(user, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.END))
            }
            val herRow = FrameLayout(ctx).apply {
                addView(her, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.START))
                // 横向流光：一道细光从左划到右，让她的气泡看着是「活」的。
                val light = View(ctx).apply {
                    background = GradientDrawable(
                        GradientDrawable.Orientation.LEFT_RIGHT,
                        intArrayOf(0x0000E5FF, 0x5500E5FF, 0x0000E5FF),
                    ).apply { cornerRadius = dp(ctx, 2).toFloat() }
                }
                sweep = light
                addView(light, FrameLayout.LayoutParams(dp(ctx, 72), dp(ctx, 2), Gravity.TOP).apply {
                    topMargin = dp(ctx, 2)
                })
            }
            val col = LinearLayout(ctx).apply {
                orientation = LinearLayout.VERTICAL
                addView(userRow)   // 先你说的
                addView(herRow)    // 再她回的
            }
            val frame = FrameLayout(ctx).apply {
                setPadding(dp(ctx, 14), 0, dp(ctx, 14), 0)
                addView(col, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM))
                alpha = 0f
            }
            val wm = ctx.getSystemService(Context.WINDOW_SERVICE) as WindowManager
            val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.TYPE_PHONE
            }
            val lp = WindowManager.LayoutParams(
                WindowManager.LayoutParams.MATCH_PARENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                type,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL
                y = dp(ctx, 120)
            }
            wm.addView(frame, lp)
            window = wm
            root = frame
            column = col
            Log.i("DshSubtitle", "overlay added")
        }.onFailure { Log.w("DshSubtitle", "overlay failed: $it") }
    }

    private fun bubble(context: Context, user: Boolean): TextView {
        val text = TextView(context).apply {
            setTextColor(Color.WHITE)
            textSize = 16.5f
            setLineSpacing(0f, 1.06f)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            setPadding(dp(context, 18), dp(context, 11), dp(context, 18), dp(context, 11))
            gravity = Gravity.CENTER_VERTICAL
            setTypeface(Typeface.DEFAULT, Typeface.BOLD)
            if (user) {
                background = GradientDrawable(
                    GradientDrawable.Orientation.TL_BR,
                    intArrayOf(Color.parseColor("#FF2E7BFF"), Color.parseColor("#FF7C4DFF")),
                ).apply {
                    cornerRadius = dp(context, 20).toFloat()
                    setStroke(dp(context, 1), Color.parseColor("#66FFFFFF"))
                }
            } else {
                background = GradientDrawable(
                    GradientDrawable.Orientation.TL_BR,
                    intArrayOf(Color.parseColor("#F2121B2B"), Color.parseColor("#F20B1322")),
                ).apply {
                    cornerRadius = dp(context, 20).toFloat()
                    setStroke(dp(context, 1), Color.parseColor("#CC00E5FF"))
                }
                setShadowLayer(dp(context, 6).toFloat(), 0f, 0f, Color.parseColor("#AA00E5FF"))
                setTextColor(Color.parseColor("#FFE8FBFF"))
            }
        }
        return text
    }

    private fun popIn(view: View?) {
        val v = view ?: return
        v.animate().cancel()
        v.alpha = 0f
        v.translationY = dp(v.context, 16).toFloat()
        v.scaleX = 0.9f
        v.scaleY = 0.9f
        v.animate()
            .alpha(1f)
            .translationY(0f)
            .scaleX(1f)
            .scaleY(1f)
            .setDuration(220)
            .setInterpolator(DecelerateInterpolator())
            .start()
    }

    /** 她的气泡「呼吸」：边框亮度来回走，外加一道来回扫的光。 */
    private fun startLife(context: Context) {
        pulse?.cancel()
        pulse = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 1500
            repeatCount = ValueAnimator.INFINITE
            repeatMode = ValueAnimator.RESTART
            addUpdateListener { anim ->
                val t = anim.animatedValue as Float
                val wave = if (t <= 0.5f) t * 2f else (1f - t) * 2f
                val alpha = (0x55 + (wave * 0xAA).toInt()).coerceIn(0x33, 0xFF)
                herBackground?.setStroke(dp(context, 1), Color.argb(alpha, 0x00, 0xE5, 0xFF))
                herBubble?.invalidate()
            }
            start()
        }
        sweep?.let { view ->
            sweepAnim?.cancel()
            sweepAnim = ValueAnimator.ofFloat(-0.3f, 1.2f).apply {
                duration = 2200
                repeatCount = ValueAnimator.INFINITE
                addUpdateListener { anim ->
                    val parent = view.parent as? View ?: return@addUpdateListener
                    val f = anim.animatedValue as Float
                    view.translationX = parent.width * f
                    view.alpha = if (f < 0f || f > 1f) 0f else 0.85f
                }
                start()
            }
        }
    }

    private fun stopLife() {
        pulse?.cancel()
        pulse = null
        sweepAnim?.cancel()
        sweepAnim = null
    }

    private fun enter() {
        val frame = root ?: return
        frame.animate().cancel()
        frame.translationY = dp(frame.context, 18).toFloat()
        frame.animate().alpha(1f).translationY(0f).setDuration(200).start()
        startLife(frame.context)
    }

    fun show(context: Context) = main.post {
        ensure(context)
        val frame = root ?: return@post
        lastUser = ""
        lastHer = ""
        userBubble?.text = ""
        userBubble?.visibility = View.GONE
        herBubble?.text = "小黄鱼在听…"
        enter()
    }

    /** 你说的话（流式，右边的气泡）。 */
    fun user(text: String) = main.post {
        val view = userBubble ?: return@post
        val clean = text.trim()
        if (clean.isEmpty()) return@post
        val fresh = view.visibility != View.VISIBLE
        view.visibility = View.VISIBLE
        if (clean != lastUser) {
            view.text = clean
            if (fresh) popIn(view)
            lastUser = clean
        }
        if (root?.alpha == 0f) enter()
    }

    /** 她的话（流式，左边的气泡）。 */
    fun assistant(text: String) = main.post {
        val view = herBubble ?: return@post
        val clean = text.trim()
        if (clean.isEmpty()) return@post
        val fresh = lastHer.isEmpty()
        if (clean != lastHer) {
            view.text = clean
            if (fresh) popIn(view)
            lastHer = clean
        }
        if (root?.alpha == 0f) enter()
    }

    /** 等回复：她的气泡打三个点。 */
    fun thinking() = main.post {
        val view = herBubble ?: return@post
        if (lastHer.isNotEmpty()) return@post
        val fresh = view.text.isEmpty()
        view.text = "···"
        if (fresh) popIn(view)
    }

    fun hide() = main.post {
        val frame = root ?: return@post
        stopLife()
        val wm = window
        frame.animate().cancel()
        frame.animate().alpha(0f).translationY(dp(frame.context, 22).toFloat()).setDuration(180)
            .withEndAction {
                // 淡出后把窗直接拆掉：留着一条透明窗会挡住宿主界面的点触。
                runCatching { wm?.removeView(frame) }
                if (root === frame) {
                    root = null
                    window = null
                    column = null
                    userBubble = null
                    herBubble = null
                    herBackground = null
                    sweep = null
                }
            }
            .start()
    }

    /** 现在有没有一条正在屏上的字幕。 */
    fun isShowing(): Boolean = root != null
}
