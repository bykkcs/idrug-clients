package pw.idrug.connections.util

import androidx.core.content.FileProvider

/**
 * App-owned FileProvider entry point.
 *
 * Some Android builds do not reliably instantiate FileProvider when the
 * AndroidX implementation is referenced directly from the manifest.
 */
class AppFileProvider : FileProvider()
