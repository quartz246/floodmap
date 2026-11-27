package com.viabox.floodmap

import android.graphics.Paint
import android.graphics.Typeface
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.max
import kotlin.math.min

/** "Water vs person": a 5'9" adult, a car and a doorway, drawn to scale, with the water level for the chosen scenario. */
@Composable
fun WaterCard(r: FloodReport) {
    val kind = Store.scenario
    val s = r.scenario(kind)
    val d = s?.depthFt
    var showMethod by remember { mutableStateOf(false) }
    Card {
        Text("How deep could it get here?", color = Secondary, fontWeight = FontWeight.SemiBold, fontSize = 16.sp)
        Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(9.dp)).background(Color(0xFF2C2C2E)).padding(2.dp), horizontalArrangement = Arrangement.spacedBy(2.dp)) {
            for (k in ScenarioKind.entries) {
                val sel = k == kind
                Text(k.tab, textAlign = TextAlign.Center, color = Color.White, fontWeight = if (sel) FontWeight.Bold else FontWeight.Normal,
                    modifier = Modifier.weight(1f).clip(RoundedCornerShape(7.dp)).background(if (sel) Color(0xFF636366) else Color.Transparent)
                        .clickable {
                            Store.scenario = k
                            val sc = r.scenario(k)
                            flog.notice("[Flood] water scenario ${k.name} depth=${sc?.depthFt?.let { fmt(it, 2) } ?: "none"} water=${sc?.waterNAVD?.let { fmt(it, 2) } ?: "-"}")
                        }.padding(vertical = 7.dp))
            }
        }
        Text(s?.title ?: "", fontWeight = FontWeight.SemiBold, color = Color.White, fontSize = 15.sp)
        if (d != null) {
            Text(if (d > 0.05) Depth.feet(d) else "Dry", fontSize = 54.sp, fontWeight = FontWeight.Black, color = if (d > 0.05) Color(0xFF64D2FF) else Color(0xFF30D158))
            Text(if (d > 0.05) "${Depth.band(d)} on an adult (5'9\")" else "Water stays ${Depth.feet(-d)} below this spot", fontSize = 22.sp, fontWeight = FontWeight.Bold, color = Color.White)
            Depth.carLine(d)?.let { Text("🚗 $it", color = Color(0xFFFF9F0A), fontWeight = FontWeight.SemiBold, fontSize = 16.sp) }
            if (d >= Depth.doorFt) Text("🚪 Over the top of a doorway (6'8\")", color = Color(0xFFFF9F0A), fontWeight = FontWeight.SemiBold, fontSize = 16.sp)
        } else {
            Text("No depth for this scenario", fontSize = 22.sp, fontWeight = FontWeight.Bold, color = Color.White)
            Text(s?.method ?: "", color = Secondary)
        }
        WaterFigure(max(0.0, d ?: 0.0), d != null, Modifier.fillMaxWidth().height(300.dp))
        if (d != null && s != null) {
            Text((if (showMethod) "▾ " else "▸ ") + "How this is worked out, and how sure it is", fontWeight = FontWeight.SemiBold, color = Accent,
                modifier = Modifier.clickable { showMethod = !showMethod }.padding(vertical = 4.dp))
            if (showMethod) {
                Text(s.method, color = Color.White, fontSize = 15.sp)
                if (s.uncertainty.isNotEmpty()) Text(s.uncertainty, color = Color.Yellow, fontWeight = FontWeight.SemiBold, fontSize = 15.sp)
                Text("Source: ${s.source}${s.asOf?.let { " · ${When.short(it)} (${When.age(it)})" } ?: ""}", color = Secondary, fontSize = 12.sp)
            }
        }
    }
}

@Composable
fun WaterFigure(depth: Double, known: Boolean, modifier: Modifier) {
    val anim by animateFloatAsState(depth.toFloat(), tween(800), label = "depth")
    Canvas(modifier) {
        val dep = anim.toDouble()
        val maxFt = max(8.0, min(dep + 1.5, 22.0))
        val top = 14f; val bottom = 26f
        val ppf = ((size.height - top - bottom) / maxFt).toFloat()
        val groundY = size.height - bottom
        fun y(ft: Double) = (groundY - ft * ppf).toFloat()
        val txt = Paint(Paint.ANTI_ALIAS_FLAG).apply { textSize = 11.sp.toPx(); typeface = Typeface.DEFAULT_BOLD; color = android.graphics.Color.WHITE }
        fun text(s: String, x: Float, yy: Float, align: Paint.Align, c: Color = Color.White, sz: Float = 11f) {
            txt.textAlign = align; txt.color = c.toArgb(); txt.textSize = sz.sp.toPx()
            drawContext.canvas.nativeCanvas.drawText(s, x, yy + txt.textSize / 3, txt)
        }

        // ground
        drawRect(Color(0xFF474747), Offset(0f, groundY), Size(size.width, bottom))

        // doorway 6'8" x 3'
        val doorW = min(3 * ppf, size.width * 0.15f); val doorX = 40.dp.toPx() / 1.6f + 40f
        val brown = Color(0xFFA2845E)
        drawRect(brown, Offset(doorX, y(Depth.doorFt)), Size(doorW, (Depth.doorFt * ppf).toFloat()), style = Stroke(4f))
        drawOval(brown, Offset(doorX + doorW - 0.5f * ppf, y(3.2)), Size(0.25f * ppf, 0.25f * ppf))

        // person 5'9"
        val px = size.width * 0.40f
        person(px, ppf, groundY)

        // car: heights to scale (sedan ~4.8 ft, wheels ~2 ft); length shortened to fit the screen
        val carL = min(14 * ppf, size.width * 0.31f); val carX = size.width * 0.67f
        car(carX, carL, ppf, groundY)

        // water
        if (known && dep > 0.01) {
            val wy = y(dep)
            val wave = Path().apply {
                moveTo(0f, wy)
                val step = 18f; var x = 0f
                while (x < size.width) { quadraticTo(x + step / 2, wy - 4, x + step, wy); x += step }
                lineTo(size.width, groundY); lineTo(0f, groundY); close()
            }
            drawPath(wave, Brush.verticalGradient(listOf(Color(0.25f, 0.65f, 1f, 0.75f), Color(0.05f, 0.25f, 0.6f, 0.85f)), startY = wy, endY = groundY))
            drawLine(Color.Cyan, Offset(0f, wy), Offset(size.width, wy), 2f)
        }

        // body markers next to the person: every landmark gets a tick; a label is skipped when it would overlap the one below it.
        var lastLabelY = Float.POSITIVE_INFINITY
        for ((name, ft) in Depth.marks) {
            val yy = y(ft)
            drawLine(Color.White.copy(alpha = 0.55f), Offset(px - 0.9f * ppf, yy), Offset(px + 1.3f * ppf, yy), 1.5f, pathEffect = PathEffect.dashPathEffect(floatArrayOf(6f, 6f)))
            if (lastLabelY - yy >= 11.sp.toPx()) { text(name, px + 1.35f * ppf, yy, Paint.Align.LEFT); lastLabelY = yy }
        }
        // car floats at ~1 ft
        val fy = y(1.0)
        drawLine(Color(0xFFFF9F0A).copy(alpha = 0.9f), Offset(carX - 6, fy), Offset(carX + carL + 6, fy), 2.5f, pathEffect = PathEffect.dashPathEffect(floatArrayOf(8f, 6f)))
        text("1 ft: car floats", carX + carL / 2, fy - 12, Paint.Align.CENTER, Color(0xFFFF9F0A), 12f)

        // ruler on the left edge
        val rx = 30.dp.toPx()
        drawLine(Color.White.copy(alpha = 0.6f), Offset(rx, groundY), Offset(rx, y(maxFt)), 1.5f)
        val stepFt = if (maxFt > 12) 4.0 else 2.0
        var f = 0.0
        while (f <= maxFt) {
            drawLine(Color.White.copy(alpha = 0.6f), Offset(rx, y(f)), Offset(rx + 6, y(f)), 1.5f)
            text("${f.toInt()} ft", rx - 4, y(f), Paint.Align.RIGHT, Color.White.copy(alpha = 0.8f))
            f += stepFt
        }
        text("ground", rx + 10, groundY + 13, Paint.Align.LEFT, Color.White.copy(alpha = 0.8f), 12f)
    }
}

private fun DrawScope.person(x: Float, ppf: Float, groundY: Float) {
    fun y(ft: Double) = (groundY - ft * ppf).toFloat()
    val c = Color(0xFFEBEBEB)
    val headD = 0.78f * ppf
    drawOval(c, Offset(x - headD / 2, y(Depth.adultFt)), Size(headD, headD))
    drawRoundRect(c, Offset(x - 0.12f * ppf, y(5.0)), Size(0.24f * ppf, 0.2f * ppf), CornerRadius(2f))
    drawRoundRect(c, Offset(x - 0.7f * ppf, y(4.85)), Size(1.4f * ppf, 1.95f * ppf), CornerRadius(0.3f * ppf))
    for (s in listOf(-1f, 1f)) drawLine(c, Offset(x + s * 0.72f * ppf, y(4.65)), Offset(x + s * 0.95f * ppf, y(2.6)), 0.32f * ppf, StrokeCap.Round)
    for (s in listOf(-1f, 1f)) drawLine(c, Offset(x + s * 0.33f * ppf, y(2.95)), Offset(x + s * 0.4f * ppf, y(0.12)), 0.42f * ppf, StrokeCap.Round)
    val p = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = android.graphics.Color.WHITE; textSize = 12.sp.toPx(); typeface = Typeface.DEFAULT_BOLD; textAlign = Paint.Align.CENTER }
    drawContext.canvas.nativeCanvas.drawText("5'9\"", x, y(Depth.adultFt) - 6, p)
}

private fun DrawScope.car(x: Float, len: Float, ppf: Float, groundY: Float) {
    fun y(ft: Double) = (groundY - ft * ppf).toFloat()
    val body = Color(0.85f, 0.2f, 0.2f)
    drawRoundRect(body, Offset(x, y(3.1)), Size(len, 2.2f * ppf), CornerRadius(0.5f * ppf))
    val cabin = Path().apply {
        moveTo(x + len * 0.22f, y(3.1)); lineTo(x + len * 0.34f, y(4.75)); lineTo(x + len * 0.70f, y(4.75)); lineTo(x + len * 0.82f, y(3.1)); close()
    }
    drawPath(cabin, body.copy(alpha = 0.85f))
    val wd = 2.1f * ppf
    for (fx in listOf(0.2f, 0.8f)) {
        drawOval(Color(0xFF1A1A1A), Offset(x + len * fx - wd / 2, groundY - wd), Size(wd, wd))
        drawOval(Color(0xFF999999), Offset(x + len * fx - wd / 4, groundY - wd * 0.75f), Size(wd / 2, wd / 2))
    }
}

@Suppress("unused") private val alignCenter = Alignment.Center
