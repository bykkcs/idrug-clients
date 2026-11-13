@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package pw.idrug.connections.home

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.ExitToApp
import androidx.compose.material.icons.rounded.Group
import androidx.compose.material.icons.rounded.GroupAdd
import androidx.compose.material.icons.rounded.Person
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import pw.idrug.connections.Application
import pw.idrug.connections.R
import pw.idrug.connections.family.FamilyInvite
import pw.idrug.connections.family.FamilyMember
import pw.idrug.connections.family.FamilyRepository
import pw.idrug.connections.family.FamilySnapshot
import pw.idrug.connections.ui.theme.IDrugSpacing

@Composable
internal fun FamilySheet(onDismiss: () -> Unit, onOpenDevices: () -> Unit) {
    val context = LocalContext.current
    val familyActionError = stringResource(R.string.family_action_error)
    val repository = remember { FamilyRepository(context, Application.getHttpClient()) }
    val scope = rememberCoroutineScope()
    var snapshot by remember { mutableStateOf<FamilySnapshot?>(null) }
    var invite by remember { mutableStateOf<FamilyInvite?>(null) }
    var loading by remember { mutableStateOf(true) }
    var working by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var joined by remember { mutableStateOf(false) }
    var refresh by remember { mutableIntStateOf(0) }
    var pendingRemoval by remember { mutableStateOf<FamilyMember?>(null) }
    var leaveConfirmation by remember { mutableStateOf(false) }

    LaunchedEffect(refresh) {
        loading = true
        error = null
        try {
            if (repository.hasPendingInvite()) {
                joined = repository.acceptPendingInvite()
            }
            snapshot = repository.load()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            error = failure.message
        } finally {
            loading = false
        }
    }

    ProfileSheetScaffold(
        title = stringResource(R.string.family_title),
        subtitle = stringResource(R.string.family_subtitle),
        icon = Icons.Rounded.Group,
        onDismiss = onDismiss,
        stableHeight = true,
        actions = {
            IconButton(onClick = { if (!loading && !working) refresh++ }, enabled = !loading && !working) {
                if (loading) CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                else Icon(Icons.Rounded.Refresh, contentDescription = stringResource(R.string.family_retry))
            }
        },
    ) {
        LazyColumn(
            modifier = Modifier.fillMaxWidth(),
            contentPadding = PaddingValues(
                start = IDrugSpacing.lg,
                end = IDrugSpacing.lg,
                bottom = IDrugSpacing.lg,
            ),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
        ) {
            if (joined) {
                item {
                    FamilyBanner(
                        text = stringResource(R.string.family_joined),
                        success = true,
                    )
                }
            }
            if (error != null) {
                item {
                    FamilyBanner(
                        text = error ?: stringResource(R.string.family_error),
                        success = false,
                    )
                }
            }
            if (snapshot == null && loading) {
                item {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(vertical = IDrugSpacing.xxl),
                        contentAlignment = Alignment.Center,
                    ) {
                        CircularProgressIndicator()
                    }
                }
            }
            snapshot?.let { data ->
                if (!data.available) {
                    item { FamilyUnavailable() }
                } else {
                    item { FamilySummary(data) }
                    item {
                        FilledTonalButton(
                            onClick = onOpenDevices,
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Icon(Icons.Rounded.Devices, contentDescription = null)
                            Spacer(Modifier.width(IDrugSpacing.xs))
                            Text(stringResource(R.string.family_manage_devices))
                        }
                    }
                    if (data.isOwner) {
                        item {
                            FamilyInviteCard(
                                canInvite = data.canInvite,
                                invite = invite,
                                working = working,
                                onCreateInvite = {
                                    if (!working && data.canInvite) scope.launch {
                                        working = true
                                        error = null
                                        try {
                                            invite = repository.createInvite()
                                        } catch (failure: Exception) {
                                            error = failure.message ?: familyActionError
                                        } finally {
                                            working = false
                                        }
                                    }
                                },
                                onShare = { url -> shareFamilyInvite(context, url) },
                                onCopy = { url -> copyFamilyInvite(context, url) },
                            )
                        }
                    }
                    item {
                        Text(
                            text = stringResource(R.string.family_members),
                            style = MaterialTheme.typography.titleMedium,
                        )
                    }
                    items(data.members.filter { it.status == "active" }, key = { it.userId }) { member ->
                        FamilyMemberRow(
                            member = member,
                            ownerCanRemove = data.isOwner && !member.isMe && member.role != "owner",
                            onRemove = { pendingRemoval = member },
                        )
                    }
                    if (!data.isOwner) {
                        item {
                            TextButton(
                                onClick = { leaveConfirmation = true },
                                enabled = !working,
                                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                            ) {
                                Icon(Icons.Rounded.ExitToApp, contentDescription = null)
                                Spacer(Modifier.width(IDrugSpacing.xs))
                                Text(stringResource(R.string.family_leave))
                            }
                        }
                    }
                }
            }
        }
    }

    pendingRemoval?.let { member ->
        AlertDialog(
            onDismissRequest = { if (!working) pendingRemoval = null },
            title = { Text(stringResource(R.string.family_remove_title, member.name)) },
            text = { Text(stringResource(R.string.family_remove_body)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        if (!working) scope.launch {
                            working = true
                            error = null
                            try {
                                snapshot = repository.removeMember(member.userId)
                                pendingRemoval = null
                            } catch (failure: Exception) {
                                error = failure.message ?: familyActionError
                            } finally {
                                working = false
                            }
                        }
                    },
                    enabled = !working,
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) { Text(stringResource(R.string.family_remove_confirm)) }
            },
            dismissButton = {
                TextButton(onClick = { pendingRemoval = null }, enabled = !working) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }

    if (leaveConfirmation) {
        AlertDialog(
            onDismissRequest = { if (!working) leaveConfirmation = false },
            title = { Text(stringResource(R.string.family_leave_title)) },
            text = { Text(stringResource(R.string.family_leave_body)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        if (!working) scope.launch {
                            working = true
                            error = null
                            try {
                                repository.leave()
                                leaveConfirmation = false
                                snapshot = repository.load()
                            } catch (failure: Exception) {
                                error = failure.message ?: familyActionError
                            } finally {
                                working = false
                            }
                        }
                    },
                    enabled = !working,
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) { Text(stringResource(R.string.family_leave_confirm)) }
            },
            dismissButton = {
                TextButton(onClick = { leaveConfirmation = false }, enabled = !working) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }
}

@Composable
private fun FamilySummary(snapshot: FamilySnapshot) {
    val progress = (snapshot.devicesUsed.toFloat() / snapshot.deviceLimit.toFloat()).coerceIn(0f, 1f)
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.primaryContainer,
        contentColor = MaterialTheme.colorScheme.onPrimaryContainer,
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(
                        text = stringResource(R.string.family_devices_usage, snapshot.devicesUsed, snapshot.deviceLimit),
                        style = MaterialTheme.typography.headlineSmall,
                        fontWeight = FontWeight.SemiBold,
                    )
                    Text(
                        text = stringResource(R.string.family_devices_free, snapshot.devicesAvailable),
                        style = MaterialTheme.typography.bodyMedium,
                    )
                }
                Text(
                    text = stringResource(R.string.family_members_count, snapshot.membersCount, snapshot.maxMembers),
                    style = MaterialTheme.typography.labelLarge,
                )
            }
            LinearProgressIndicator(
                progress = progress,
                modifier = Modifier.fillMaxWidth(),
                color = MaterialTheme.colorScheme.primary,
                trackColor = MaterialTheme.colorScheme.onPrimaryContainer.copy(alpha = 0.16f),
            )
            snapshot.expiresAt?.let {
                Text(
                    text = stringResource(R.string.family_expires, familyDate(it)),
                    style = MaterialTheme.typography.bodySmall,
                )
            }
        }
    }
}

@Composable
private fun FamilyInviteCard(
    canInvite: Boolean,
    invite: FamilyInvite?,
    working: Boolean,
    onCreateInvite: () -> Unit,
    onShare: (String) -> Unit,
    onCopy: (String) -> Unit,
) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
            ) {
                Icon(Icons.Rounded.GroupAdd, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
                Column(Modifier.weight(1f)) {
                    Text(stringResource(R.string.family_invite), style = MaterialTheme.typography.titleMedium)
                    Text(
                        stringResource(R.string.family_invite_support),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            if (invite == null) {
                Button(onClick = onCreateInvite, enabled = canInvite && !working) {
                    if (working) {
                        CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                        Spacer(Modifier.width(IDrugSpacing.xs))
                        Text(stringResource(R.string.family_creating_invite))
                    } else {
                        Icon(Icons.Rounded.GroupAdd, contentDescription = null)
                        Spacer(Modifier.width(IDrugSpacing.xs))
                        Text(stringResource(R.string.family_invite))
                    }
                }
            } else {
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.large,
                    color = MaterialTheme.colorScheme.surfaceContainer,
                ) {
                    Text(
                        text = invite.url,
                        modifier = Modifier.padding(IDrugSpacing.md),
                        style = MaterialTheme.typography.bodyMedium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
                    FilledTonalButton(onClick = { onShare(invite.url) }) {
                        Icon(Icons.Rounded.Share, contentDescription = null)
                        Spacer(Modifier.width(IDrugSpacing.xs))
                        Text(stringResource(R.string.family_share))
                    }
                    TextButton(onClick = { onCopy(invite.url) }) {
                        Icon(Icons.Rounded.ContentCopy, contentDescription = null)
                        Spacer(Modifier.width(IDrugSpacing.xs))
                        Text(stringResource(R.string.family_copy))
                    }
                }
            }
        }
    }
}

@Composable
private fun FamilyMemberRow(
    member: FamilyMember,
    ownerCanRemove: Boolean,
    onRemove: () -> Unit,
) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
    ) {
        Row(
            modifier = Modifier.padding(IDrugSpacing.md),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
        ) {
            Surface(
                modifier = Modifier.size(44.dp),
                shape = MaterialTheme.shapes.large,
                color = if (member.role == "owner") MaterialTheme.colorScheme.primaryContainer
                else MaterialTheme.colorScheme.secondaryContainer,
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(Icons.Rounded.Person, contentDescription = null)
                }
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
                    Text(
                        text = member.name,
                        style = MaterialTheme.typography.titleSmall,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (member.isMe) {
                        Text(
                            text = stringResource(R.string.family_you),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.primary,
                        )
                    }
                }
                val ownerLabel = stringResource(R.string.family_owner)
                val deviceLabel = stringResource(R.string.family_member_devices, member.devices)
                val memberMeta = if (member.role == "owner") "$ownerLabel · $deviceLabel" else deviceLabel
                Text(
                    text = memberMeta,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            if (ownerCanRemove) {
                IconButton(onClick = onRemove) {
                    Icon(
                        Icons.Rounded.DeleteOutline,
                        contentDescription = stringResource(R.string.family_remove),
                        tint = MaterialTheme.colorScheme.error,
                    )
                }
            }
        }
    }
}

@Composable
private fun FamilyUnavailable() {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
        ) {
            Icon(Icons.Rounded.Group, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
            Text(stringResource(R.string.family_unavailable_title), style = MaterialTheme.typography.titleMedium)
            Text(
                stringResource(R.string.family_unavailable_body),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun FamilyBanner(text: String, success: Boolean) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = if (success) MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.errorContainer,
        contentColor = if (success) MaterialTheme.colorScheme.onSecondaryContainer else MaterialTheme.colorScheme.onErrorContainer,
    ) {
        Text(text, modifier = Modifier.padding(IDrugSpacing.md), style = MaterialTheme.typography.bodyMedium)
    }
}

private fun familyDate(raw: String): String = runCatching {
    OffsetDateTime.parse(raw)
        .atZoneSameInstant(ZoneId.systemDefault())
        .format(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM))
}.getOrDefault(raw.take(10))

private fun shareFamilyInvite(context: Context, url: String) {
    val intent = Intent(Intent.ACTION_SEND)
        .setType("text/plain")
        .putExtra(Intent.EXTRA_TEXT, url)
    runCatching { context.startActivity(Intent.createChooser(intent, null)) }
}

private fun copyFamilyInvite(context: Context, url: String) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    clipboard.setPrimaryClip(ClipData.newPlainText("iDrug Family", url))
}
