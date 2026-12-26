package org.local.emulatte.lab

import android.app.Activity
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Bundle
import android.os.Process
import android.view.WindowManager
import android.widget.TextView
import kotlin.math.PI
import kotlin.math.roundToInt
import kotlin.math.sin

/** A measured opening, a gap, a chirp and a long tone with a non-integral
 * number of cycles per Android period. The lab stops this activity early. */
class AudioActivity : Activity() {
    @Volatile private var stopped = false

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        setContentView(TextView(this).apply { text = "Speaker test" })
        Thread({ playSignal() }, "lab-tone").start()
    }

    override fun onDestroy() {
        stopped = true
        super.onDestroy()
    }

    private fun playSignal() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        val rate = 48000
        val track = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(rate)
                .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setBufferSizeInBytes(rate) // 250 ms of interleaved stereo S16
            .build()
        try {
            val block = ShortArray(2 * 480)
            val tone = ShortArray(rate) { (4096 * sin(2 * PI * 997 * it / rate)).roundToInt().toShort() }
            for (base in 0 until 82 * rate step 480) {
                if (stopped) break
                for (i in 0 until 480) {
                    val frame = base + i
                    val sample: Short = when {
                        frame < 2 * rate -> {
                            val peak = if (frame < rate / 10) 2048 else 4096
                            (peak * sin(2 * PI * 1000 * frame / rate)).roundToInt().toShort()
                        }
                        frame < 5 * rate / 2 -> 0
                        frame < 3 * rate -> {
                            val t = frame.toDouble() / rate - 2.5
                            (4096 * sin(2 * PI * (500 * t + 2000 * t * t))).roundToInt().toShort()
                        }
                        else -> tone[frame % rate]
                    }
                    block[2 * i] = sample
                    block[2 * i + 1] = sample
                }
                // Prefill without waiting for a stopped track to consume data.
                if (base == rate / 10) track.play()
                check(track.write(block, 0, block.size, AudioTrack.WRITE_BLOCKING) == block.size)
            }
            track.stop()
        } finally {
            track.release()
        }
    }
}
