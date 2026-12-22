package com.mohamed.kotlintest

import android.app.Activity
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.View
import com.google.gson.Gson

/**
 * Kotlin proof activity: it draws what it knows about itself, and it builds
 * that text with Gson, a jar that came from Maven and had to be resolved,
 * compiled against and dexed for this to link at all.
 */
class MainActivity : Activity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(ProofView())
        Log.i(TAG, "KOTLINTEST OK " + facts())
    }

    private fun facts(): String {
        val map = linkedMapOf(
            "built" to "without Gradle",
            "language" to "kotlin",
            "package" to packageName,
            "android" to Build.VERSION.RELEASE,
            "sdk" to Build.VERSION.SDK_INT.toString(),
            "label" to getString(R.string.app_name)
        )
        map["gson"] = Gson().toJson(map).length.toString() + " bytes of json"
        return Gson().toJson(map)
    }

    private inner class ProofView : View(this@MainActivity) {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        private val text = facts()

        override fun onDraw(canvas: Canvas) {
            canvas.drawColor(Color.rgb(10, 12, 24))
            paint.color = Color.rgb(120, 160, 255)
            canvas.drawCircle(width / 2f, height * 0.26f, minOf(width, height) * 0.12f, paint)

            paint.color = Color.WHITE
            paint.textSize = maxOf(28f, width / 22f)
            paint.textAlign = Paint.Align.CENTER
            canvas.drawText("Kotlin APK", width / 2f, height * 0.5f, paint)
            canvas.drawText("without Gradle", width / 2f, height * 0.5f + paint.textSize * 1.2f, paint)

            paint.color = Color.rgb(150, 158, 175)
            paint.textSize = maxOf(18f, width / 44f)
            var y = height * 0.66f
            for (line in text.replace("{", "").replace("}", "").split(",")) {
                canvas.drawText(line.trim(), width / 2f, y, paint)
                y += paint.textSize * 1.5f
            }
        }
    }

    companion object {
        private const val TAG = "KOTLINTEST"
    }
}
