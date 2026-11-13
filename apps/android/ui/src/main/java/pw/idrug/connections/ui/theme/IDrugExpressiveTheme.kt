package pw.idrug.connections.ui.theme

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.googlefonts.Font
import androidx.compose.ui.text.googlefonts.GoogleFont
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import pw.idrug.connections.R

object IDrugSpacing {
    val xxs = 4.dp
    val xs = 8.dp
    val sm = 12.dp
    val md = 16.dp
    val lg = 24.dp
    val xl = 32.dp
    val xxl = 48.dp
}

object IDrugSize {
    val contentMaxWidth = 840.dp
    val wideContentMaxWidth = 1040.dp
    val touchTarget = 48.dp
}

private val LightColors = lightColorScheme(
    primary = Color(0xFF53669B),
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = Color(0xFFDCE2FF),
    onPrimaryContainer = Color(0xFF0C1B3C),
    inversePrimary = Color(0xFFB5C5FF),
    secondary = Color(0xFF5B6073),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFDFE2F9),
    onSecondaryContainer = Color(0xFF181C2C),
    tertiary = Color(0xFF755570),
    onTertiary = Color(0xFFFFFFFF),
    tertiaryContainer = Color(0xFFFFD7F5),
    onTertiaryContainer = Color(0xFF2C122A),
    background = Color(0xFFF9F7FF),
    onBackground = Color(0xFF1B1B21),
    surface = Color(0xFFF9F7FF),
    onSurface = Color(0xFF1B1B21),
    surfaceVariant = Color(0xFFE2E2EC),
    onSurfaceVariant = Color(0xFF45464F),
    surfaceTint = Color(0xFF53669B),
    inverseSurface = Color(0xFF303036),
    inverseOnSurface = Color(0xFFF2F0F7),
    error = Color(0xFFBA1A1A),
    onError = Color(0xFFFFFFFF),
    errorContainer = Color(0xFFFFDAD6),
    onErrorContainer = Color(0xFF410002),
    outline = Color(0xFF767780),
    outlineVariant = Color(0xFFC6C6D0),
    scrim = Color(0xFF000000),
    surfaceBright = Color(0xFFF9F7FF),
    surfaceDim = Color(0xFFDAD8E0),
    surfaceContainerLowest = Color(0xFFFFFFFF),
    surfaceContainerLow = Color(0xFFF3F1FA),
    surfaceContainer = Color(0xFFEDEBF4),
    surfaceContainerHigh = Color(0xFFE7E5EE),
    surfaceContainerHighest = Color(0xFFE1DFE8),
    primaryFixed = Color(0xFFDCE2FF),
    primaryFixedDim = Color(0xFFB5C5FF),
    onPrimaryFixed = Color(0xFF0C1B3C),
    onPrimaryFixedVariant = Color(0xFF3B4E81),
    secondaryFixed = Color(0xFFDFE2F9),
    secondaryFixedDim = Color(0xFFC3C6DD),
    onSecondaryFixed = Color(0xFF181C2C),
    onSecondaryFixedVariant = Color(0xFF44485A),
    tertiaryFixed = Color(0xFFFFD7F5),
    tertiaryFixedDim = Color(0xFFE5BADC),
    onTertiaryFixed = Color(0xFF2C122A),
    onTertiaryFixedVariant = Color(0xFF5B3E57),
)

private val DarkColors = darkColorScheme(
    primary = Color(0xFFB5C5FF),
    onPrimary = Color(0xFF233766),
    primaryContainer = Color(0xFF3B4E81),
    onPrimaryContainer = Color(0xFFDCE2FF),
    inversePrimary = Color(0xFF53669B),
    secondary = Color(0xFFC3C6DD),
    onSecondary = Color(0xFF2D3142),
    secondaryContainer = Color(0xFF44485A),
    onSecondaryContainer = Color(0xFFDFE2F9),
    tertiary = Color(0xFFE5BADC),
    onTertiary = Color(0xFF432841),
    tertiaryContainer = Color(0xFF5B3E57),
    onTertiaryContainer = Color(0xFFFFD7F5),
    background = Color(0xFF121318),
    onBackground = Color(0xFFE3E2EA),
    surface = Color(0xFF121318),
    onSurface = Color(0xFFE3E2EA),
    surfaceVariant = Color(0xFF45464F),
    onSurfaceVariant = Color(0xFFC6C6D0),
    surfaceTint = Color(0xFFB5C5FF),
    inverseSurface = Color(0xFFE3E2EA),
    inverseOnSurface = Color(0xFF303036),
    error = Color(0xFFFFB4AB),
    onError = Color(0xFF690005),
    errorContainer = Color(0xFF93000A),
    onErrorContainer = Color(0xFFFFDAD6),
    outline = Color(0xFF90919B),
    outlineVariant = Color(0xFF45464F),
    scrim = Color(0xFF000000),
    surfaceBright = Color(0xFF38393F),
    surfaceDim = Color(0xFF121318),
    surfaceContainerLowest = Color(0xFF0D0E13),
    surfaceContainerLow = Color(0xFF1A1B20),
    surfaceContainer = Color(0xFF1E1F24),
    surfaceContainerHigh = Color(0xFF292A30),
    surfaceContainerHighest = Color(0xFF34343A),
    primaryFixed = Color(0xFFDCE2FF),
    primaryFixedDim = Color(0xFFB5C5FF),
    onPrimaryFixed = Color(0xFF0C1B3C),
    onPrimaryFixedVariant = Color(0xFF3B4E81),
    secondaryFixed = Color(0xFFDFE2F9),
    secondaryFixedDim = Color(0xFFC3C6DD),
    onSecondaryFixed = Color(0xFF181C2C),
    onSecondaryFixedVariant = Color(0xFF44485A),
    tertiaryFixed = Color(0xFFFFD7F5),
    tertiaryFixedDim = Color(0xFFE5BADC),
    onTertiaryFixed = Color(0xFF2C122A),
    onTertiaryFixedVariant = Color(0xFF5B3E57),
)

private val GoogleSans = GoogleFont("Google Sans", bestEffort = true)

private val GoogleFontsProvider = GoogleFont.Provider(
    providerAuthority = "com.google.android.gms.fonts",
    providerPackage = "com.google.android.gms",
    certificates = R.array.com_google_android_gms_fonts_certs,
)

private val GoogleSansFamily = FontFamily(
    Font(
        googleFont = GoogleSans,
        fontProvider = GoogleFontsProvider,
        weight = FontWeight.Normal,
    ),
    Font(
        googleFont = GoogleSans,
        fontProvider = GoogleFontsProvider,
        weight = FontWeight.Medium,
    ),
    Font(
        googleFont = GoogleSans,
        fontProvider = GoogleFontsProvider,
        weight = FontWeight.SemiBold,
    ),
    Font(
        googleFont = GoogleSans,
        fontProvider = GoogleFontsProvider,
        weight = FontWeight.Bold,
    ),
)

private val ExpressiveShapes = Shapes(
    extraSmall = RoundedCornerShape(8.dp),
    small = RoundedCornerShape(12.dp),
    medium = RoundedCornerShape(16.dp),
    large = RoundedCornerShape(20.dp),
    extraLarge = RoundedCornerShape(28.dp),
    largeIncreased = RoundedCornerShape(24.dp),
    extraLargeIncreased = RoundedCornerShape(32.dp),
    extraExtraLarge = RoundedCornerShape(36.dp),
)

private val ExpressiveTypography = Typography(
    displayLarge = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 57.sp,
        lineHeight = 64.sp,
        letterSpacing = (-0.25).sp,
    ),
    displayMedium = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 45.sp,
        lineHeight = 52.sp,
    ),
    displaySmall = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 36.sp,
        lineHeight = 44.sp,
    ),
    headlineLarge = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 32.sp,
        lineHeight = 40.sp,
        letterSpacing = (-0.2).sp,
    ),
    headlineMedium = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 28.sp,
        lineHeight = 36.sp,
        letterSpacing = (-0.1).sp,
    ),
    headlineSmall = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 24.sp,
        lineHeight = 32.sp,
    ),
    titleLarge = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 22.sp,
        lineHeight = 28.sp,
        letterSpacing = 0.sp,
    ),
    titleMedium = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 16.sp,
        lineHeight = 24.sp,
        letterSpacing = 0.sp,
    ),
    titleSmall = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 14.sp,
        lineHeight = 20.sp,
        letterSpacing = 0.sp,
    ),
    bodyLarge = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 16.sp,
        lineHeight = 24.sp,
        letterSpacing = 0.sp,
    ),
    bodyMedium = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 14.sp,
        lineHeight = 20.sp,
        letterSpacing = 0.sp,
    ),
    bodySmall = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Normal,
        fontSize = 12.sp,
        lineHeight = 16.sp,
        letterSpacing = 0.1.sp,
    ),
    labelLarge = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 14.sp,
        lineHeight = 20.sp,
        letterSpacing = 0.sp,
    ),
    labelMedium = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 12.sp,
        lineHeight = 16.sp,
        letterSpacing = 0.1.sp,
    ),
    labelSmall = TextStyle(
        fontFamily = GoogleSansFamily,
        fontWeight = FontWeight.Medium,
        fontSize = 11.sp,
        lineHeight = 16.sp,
        letterSpacing = 0.1.sp,
    ),
)

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun IDrugExpressiveTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    dynamicColor: Boolean = true,
    content: @Composable () -> Unit,
) {
    val context = LocalContext.current
    val colors = when {
        dynamicColor && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && darkTheme ->
            dynamicDarkColorScheme(context)
        dynamicColor && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S ->
            dynamicLightColorScheme(context)
        darkTheme -> DarkColors
        else -> LightColors
    }

    MaterialExpressiveTheme(
        colorScheme = colors,
        motionScheme = MotionScheme.expressive(),
        typography = ExpressiveTypography,
        shapes = ExpressiveShapes,
        content = content,
    )
}
