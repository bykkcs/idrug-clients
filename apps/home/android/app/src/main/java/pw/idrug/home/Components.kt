@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)
package pw.idrug.home

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.shape.CircleShape

@Composable
internal fun Pane(list:LazyListState=rememberLazyListState(), content:LazyListScope.()->Unit) {
    Box(Modifier.fillMaxSize(),contentAlignment=Alignment.TopCenter) {
        LazyColumn(modifier=Modifier.widthIn(max=IDrugSize.contentMaxWidth).fillMaxHeight().fillMaxWidth(),
            contentPadding=PaddingValues(start=16.dp,end=16.dp,top=10.dp,bottom=28.dp),state=list,content=content)
    }
}

@Composable
internal fun Section(title:String, actions:@Composable RowScope.()->Unit={}) {
    Row(Modifier.fillMaxWidth().padding(top=12.dp,start=6.dp,bottom=4.dp).heightIn(min=44.dp),
        verticalAlignment=Alignment.CenterVertically) {
        Text(title,Modifier.weight(1f).semantics{heading()},style=MaterialTheme.typography.titleMediumEmphasized,
            color=MaterialTheme.colorScheme.primary)
        actions()
    }
}

@Composable
internal fun MenuRow(
    title:String,hint:String?,icon:ImageVector,index:Int,count:Int,enabled:Boolean=true,
    trailing:(@Composable ()->Unit)?=null, click:(()->Unit)?=null
) {
    val colors=ListItemDefaults.segmentedColors(containerColor=MaterialTheme.colorScheme.surfaceContainerLow,
        leadingContentColor=MaterialTheme.colorScheme.primary,supportingContentColor=MaterialTheme.colorScheme.onSurfaceVariant)
    val lead:@Composable ()->Unit={Icon(icon,null)}
    val support:(@Composable ()->Unit)?=if(hint.isNullOrBlank()) null else { { Text(hint,style=MaterialTheme.typography.bodyMedium) } }
    val head:@Composable ()->Unit={Text(title,style=MaterialTheme.typography.titleMediumEmphasized)}
    val shape=ListItemDefaults.segmentedShapes(index,count)
    if (click!=null) {
        SegmentedListItem(onClick=click,enabled=enabled,shapes=shape,colors=colors,leadingContent=lead,
            supportingContent=support,trailingContent=trailing ?: { Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight,null) },content=head)
    } else SegmentedListItem(shapes=shape,colors=colors,leadingContent=lead,supportingContent=support,trailingContent=trailing,content=head)
    if (index<count-1) GroupDivider()
}

@Composable
internal fun ToggleRow(title:String, hint:String?, icon:ImageVector, value:Boolean, index:Int,count:Int,
    enabled:Boolean=true, onToggle:(Boolean)->Unit) {
    SegmentedListItem(checked=value,onCheckedChange=onToggle,
        enabled=enabled, shapes=ListItemDefaults.segmentedShapes(index,count),
        colors=ListItemDefaults.segmentedColors(containerColor=MaterialTheme.colorScheme.surfaceContainerLow,
            selectedContainerColor=MaterialTheme.colorScheme.surfaceContainerLow,
            leadingContentColor=MaterialTheme.colorScheme.primary),
        leadingContent={Icon(icon,null)},
        supportingContent=if(hint==null)null else { {Text(hint,style=MaterialTheme.typography.bodyMedium)} },
        trailingContent={ Switch(value,onCheckedChange=null,enabled=enabled) }) {
        Text(title,style=MaterialTheme.typography.titleMediumEmphasized)
    }
    if (index<count-1) GroupDivider()
}

@Composable
internal fun SearchField(value:String,placeholder:String,update:(String)->Unit) {
    val focus=LocalFocusManager.current
    OutlinedTextField(value,{update(it.take(128))},Modifier.fillMaxWidth().padding(vertical=6.dp),
        shape=CircleShape,singleLine=true,leadingIcon={Icon(Icons.Rounded.Search,null)},
        keyboardOptions=KeyboardOptions(imeAction=ImeAction.Search),keyboardActions=KeyboardActions(onSearch={focus.clearFocus()}),
        placeholder={Text(placeholder,maxLines=1,overflow=TextOverflow.Ellipsis)},
        trailingIcon=if (value.isEmpty()) null else { {IconButton(onClick={update("")}){Icon(Icons.Rounded.Close,"Очистить поиск")}} })
}

@Composable
internal fun Hint(text:String,error:Boolean=false) {
    Text(text,Modifier.fillMaxWidth().padding(horizontal=6.dp,vertical=8.dp),
        style=MaterialTheme.typography.bodyMedium,
        color=if(error) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant)
}

@Composable
internal fun Confirm(title:String,message:String,positive:String,close:()->Unit,danger:Boolean=false,dismiss:String="Отмена",ok:()->Unit) {
    val colors=MaterialTheme.colorScheme
    AlertDialog(modifier=Modifier.width(352.dp),onDismissRequest=close,title={Text(title)}, text={Text(message,Modifier.verticalScroll(rememberScrollState()))},
        confirmButton={ Button(onClick={close();ok()}, colors=if (danger)
            ButtonDefaults.buttonColors(containerColor=colors.error,contentColor=colors.onError)
            else ButtonDefaults.buttonColors()){Text(positive)} },
        dismissButton={TextButton(onClick=close){Text(dismiss)}})
}

@Composable
internal fun FormSheet(
    title:String,icon:ImageVector,close:()->Unit,enabled:Boolean,onSave:()->Unit,
    action:String="Готово",content:@Composable ColumnScope.()->Unit
) {
    ProfileSheetScaffold(title=title,onDismiss=close,icon=icon,modifier=Modifier.imePadding()) {
        Column(Modifier.weight(1f,fill=false).fillMaxWidth().verticalScroll(rememberScrollState())
            .padding(start=20.dp,end=20.dp,top=6.dp,bottom=12.dp),
            verticalArrangement=Arrangement.spacedBy(10.dp)) {
            content()
        }
        Button(onClick=onSave,enabled=enabled,modifier=Modifier.padding(start=20.dp,end=20.dp,bottom=16.dp)
            .fillMaxWidth().heightIn(min=52.dp)) {Text(action)}
    }
}

@Composable
internal fun InputName(title:String, value:String, close:()->Unit, save:(String)->Unit) {
    var text by remember { mutableStateOf(value) }
    val valid=labelAllowed(text.trim())
    FormSheet(title,Icons.Rounded.Edit,close,valid && text.trim()!=value,{close();save(text.trim())}) {
        OutlinedTextField(text,{ if (it.length<=80) text=it },Modifier.fillMaxWidth(),label={Text("Название")},singleLine=true,
            isError=text.isNotEmpty() && !valid,supportingText={Text("До 40 символов")})
    }
}
