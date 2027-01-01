@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)
package pw.idrug.home

import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.animation.animateColorAsState
import kotlin.math.*

private val spans = listOf(300 to "5 мин",3600 to "Час",86400 to "Сутки")
private fun scalePeak(graph: Graph): Double {
    val peak = graph.points.maxOfOrNull { p -> p.speed?.let { max(it.up,it.down) } ?: 0.0 } ?: 0.0
    if (peak<=0) return 1000.0
    val unit = 10.0.pow(floor(log10(peak)))
    return (listOf(1.0,2.0,2.5,5.0,10.0).firstOrNull { unit*it >= peak } ?: 10.0)*unit
}

@Composable
internal fun PeriodSelector(period: Int, change: (Int) -> Unit) {
    val colors = MaterialTheme.colorScheme
    Surface(color = colors.surfaceContainerHigh, shape = MaterialTheme.shapes.extraLarge) {
        Row(Modifier.fillMaxWidth().padding(4.dp).selectableGroup()) {
            spans.forEach { (seconds,label) ->
                val selected = seconds==period
                val fill by animateColorAsState(if(selected) colors.primary else colors.surfaceContainerHigh, label="period")
                Surface(selected = selected, onClick={ change(seconds) }, modifier=Modifier.weight(1f)
                    .heightIn(min=48.dp).semantics { role = Role.Tab }, shape=MaterialTheme.shapes.extraLarge,
                    color = fill, contentColor=if(selected) colors.onPrimary else colors.onSurfaceVariant) {
                    Box(Modifier.padding(horizontal=2.dp, vertical=4.dp),contentAlignment=Alignment.Center) {
                        Text(label, style=MaterialTheme.typography.labelLarge, textAlign=TextAlign.Center)
                    }
                }
            }
        }
    }
}

@Composable
private fun RateLegend(down: Boolean, speed: Double?, volume: Long?, tint:Color, modifier:Modifier) {
    Column(modifier.semantics(mergeDescendants=true){}) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement=Arrangement.spacedBy(4.dp)) {
            Icon(if (down) Icons.Rounded.ArrowDownward else Icons.Rounded.ArrowUpward,null,Modifier.size(18.dp), tint)
            Text(if (down) "Загрузка" else "Отдача", style = MaterialTheme.typography.labelLarge, color=tint)
        }
        Text(rate(speed),style=MaterialTheme.typography.titleLargeEmphasized)
        Text(bytes(volume),style=MaterialTheme.typography.bodyMedium,color=MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
internal fun TrafficGraph(
    graph: Graph?, speed: Throughput?, history: Boolean, period: Int,
    selectPeriod:(Int)->Unit, unavailable: Boolean, error: Boolean,
    title: String = "Трафик сети"
) {
    val colors=MaterialTheme.colorScheme
    val down=colors.primary
    val up=colors.tertiary
    val hasData = graph!=null && graph.duration>0
    var inspect by remember(period, graph?.step) { mutableStateOf<Long?>(null) }
    val index = if (inspect!=null && graph!=null) ((inspect!!-graph.start)/(graph.step*1000L)).toInt()
        .takeIf { it in graph.points.indices } else null
    val selected = if (index!=null) graph?.points?.get(index) else null
    val current = if (selected!=null) selected.speed else speed
    val totalDown = if (selected!=null) selected.rx.takeIf { selected.ms>0 } else graph?.rx?.takeIf { hasData }
    val totalUp = if (selected!=null) selected.tx.takeIf { selected.ms>0 } else graph?.tx?.takeIf { hasData }
    Surface(color=colors.surfaceContainerLow,shape=MaterialTheme.shapes.extraLarge,modifier=Modifier.fillMaxWidth()) {
        Column(Modifier.padding(horizontal=16.dp,vertical=14.dp), verticalArrangement=Arrangement.spacedBy(12.dp)) {
            Row(Modifier.fillMaxWidth(), verticalAlignment=Alignment.CenterVertically) {
                Text(title,Modifier.weight(1f).semantics{heading()},style=MaterialTheme.typography.titleMediumEmphasized)
                if (index!=null) TextButton(onClick={inspect=null}) { Text("Сейчас") }
                else Text(if (!history) "5 мин" else "Сейчас",style=MaterialTheme.typography.labelMedium,color=colors.onSurfaceVariant)
            }
            BoxWithConstraints(Modifier.fillMaxWidth()) {
                if (maxWidth / LocalDensity.current.fontScale < 250.dp) {
                    Column(verticalArrangement=Arrangement.spacedBy(10.dp)) {
                        RateLegend(true,current?.down,totalDown,down,Modifier.fillMaxWidth())
                        RateLegend(false,current?.up,totalUp,up,Modifier.fillMaxWidth())
                    }
                } else Row(horizontalArrangement=Arrangement.spacedBy(8.dp)) {
                    RateLegend(true,current?.down,totalDown,down,Modifier.weight(1f))
                    RateLegend(false,current?.up,totalUp,up,Modifier.weight(1f))
                }
            }
            if (graph!=null && hasData) {
                val peak=remember(graph) { scalePeak(graph) }
                val format=if (graph.step<60) "HH:mm:ss" else "HH:mm"
                val describe = if (index==null) "График скорости. Получено " + bytes(graph.rx) + ", отправлено " +
                    bytes(graph.tx) + ". Шкала до " + rate(peak)
                    else timeLabel(graph.time(index),format) + ". Загрузка " + rate(current?.down) + ", отдача " + rate(current?.up)
                val n=graph.points.size
                Column {
                    Row(verticalAlignment=Alignment.CenterVertically) {
                        Text(rate(peak),style=MaterialTheme.typography.labelSmall,color=colors.onSurfaceVariant)
                        Spacer(Modifier.weight(1f))
                        if (index!=null) Text(timeLabel(graph.time(index),format),style=MaterialTheme.typography.labelMedium,color=colors.primary)
                    }
                    val latest by rememberUpdatedState(graph)
                    CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Ltr) {
                        Canvas(Modifier.fillMaxWidth().height(116.dp).padding(vertical=6.dp).testTag("speed-graph")
                            .semantics {
                                contentDescription=describe
                                customActions=listOf(
                                    CustomAccessibilityAction("Предыдущий замер") {
                                        inspect=graph.time(((index ?: n)-1).coerceAtLeast(0)); true
                                    },
                                    CustomAccessibilityAction("Следующий замер") {
                                        inspect=if (index==null || index==n-1) null else graph.time(index+1); true
                                    },
                                    CustomAccessibilityAction("Сейчас") { inspect=null; true }
                                )
                            }
                            .pointerInput(n) {
                                detectTapGestures {
                                    val k=(it.x/size.width*(n-1)).roundToInt().coerceIn(0,n-1)
                                    val time=latest.time(k)
                                    inspect=if (inspect==time) null else time
                                }
                            }.pointerInput(n) {
                                detectHorizontalDragGestures { event, _ ->
                                    val k=(event.position.x/size.width*(n-1)).roundToInt().coerceIn(0,n-1)
                                    inspect=latest.time(k)
                                }
                            }) {
                            val floor=size.height
                            val dx=size.width/(n-1)
                            fun x(i:Int) = i*dx
                            fun y(value:Double)=floor*(1f-(value/peak).toFloat().coerceIn(0f,1f))
                            for (i in 0..2) drawLine(colors.outlineVariant.copy(alpha=.65f),Offset(0f,floor*i/2),Offset(size.width,floor*i/2),1.dp.toPx())
                            fun drawSeries(rx:Boolean,color:Color) {
                                var i=0
                                while (i<n) {
                                    if (graph.points[i].ms==0L) { i++;continue }
                                    val start=i
                                    val line=Path()
                                    while (i<n) {
                                        val rate=graph.points[i].speed ?: break
                                        val ordinate=y(if (rx) rate.down else rate.up)
                                        if (start==i) line.moveTo(x(i),ordinate) else line.lineTo(x(i),ordinate)
                                        if (index==i || (i==start && graph.points.getOrNull(i+1)?.speed==null)) {
                                            drawCircle(color,4.dp.toPx(),Offset(x(i),ordinate))
                                        }
                                        i++
                                    }
                                    drawPath(line,color,style=Stroke(width=if(rx) 2.4.dp.toPx() else 2.dp.toPx(),
                                        join=StrokeJoin.Round,cap=StrokeCap.Round,
                                        pathEffect=if(rx) null else PathEffect.dashPathEffect(floatArrayOf(6.dp.toPx(),4.dp.toPx()))))
                                    if (rx) {
                                        line.lineTo(x(i-1),floor)
                                        line.lineTo(x(start),floor)
                                        line.close()
                                        drawPath(line,Brush.verticalGradient(listOf(color.copy(alpha=.22f),color.copy(alpha=.015f))))
                                    }
                                }
                            }
                            if (index!=null) drawLine(colors.onSurfaceVariant,Offset(x(index),0f),Offset(x(index),floor),1.dp.toPx())
                            drawSeries(true,down)
                            drawSeries(false,up)
                        }
                        Row(Modifier.fillMaxWidth(), horizontalArrangement=Arrangement.SpaceBetween) {
                            for (at in listOf(graph.start,graph.start+(graph.end-graph.start)/2,graph.end))
                                Text(timeLabel(if(at==graph.end)graph.time(n-1) else at),style=MaterialTheme.typography.labelSmall,color=colors.onSurfaceVariant)
                        }
                    }
                }
            } else Box(Modifier.fillMaxWidth().heightIn(min=145.dp),contentAlignment=Alignment.Center) {
                Text(when {
                    unavailable -> "Счётчики недоступны"
                    error -> "Не удалось получить историю"
                    else -> "Собираем первые замеры…"
                },textAlign=TextAlign.Center, style=MaterialTheme.typography.bodyMedium,color=colors.onSurfaceVariant)
            }
            if (history) PeriodSelector(period,selectPeriod)
            if (graph!=null && hasData && index==null) {
                val observed = graph.duration / 1000
                val hint=when {
                    error -> "Показаны только замеры приложения"
                    graph.partial -> "Часть трафика может не учитываться"
                    observed < period - graph.step -> "Данные за " + elapsed(observed)
                    else -> null
                }
                if (hint!=null) Text(hint,style=MaterialTheme.typography.labelMedium,color=colors.onSurfaceVariant)
            }
        }
    }
}
