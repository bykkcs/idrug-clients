use std::{path::PathBuf, process::Command};
// Use the very same 32px frame as Explorer and the tray. The bundled
// ICO contains uncompressed bottom-up BGRA bitmaps. Convert at build time
// so the GUI need not keep a second image decoder or a large icon in RAM.
fn window_icon() -> Vec<u8> {
    let ico = include_bytes!("../../assets/icons/idrug.ico");
    let count = u16::from_le_bytes([ico[4], ico[5]]) as usize;
    let entry = ico[6..6 + 16 * count]
        .chunks_exact(16)
        .find(|f| f[0..2] == [32, 32] && f[6..8] == [32, 0])
        .expect("32-bit 32px icon frame");
    let offset = u32::from_le_bytes(entry[12..16].try_into().unwrap()) as usize;
    let frame = &ico[offset..];
    assert_eq!(frame[..4], 40u32.to_le_bytes());
    assert_eq!(frame[16..20], 0u32.to_le_bytes());
    let mut rgba = Vec::with_capacity(4096);
    for row in frame[40..40 + 4096].chunks_exact(128).rev() {
        for p in row.chunks_exact(4) {
            rgba.extend([p[2], p[1], p[0], p[3]]);
        }
    }
    rgba
}

fn main() {
    std::fs::write(
        PathBuf::from(std::env::var_os("OUT_DIR").expect("build output")).join("window.rgba"),
        window_icon(),
    )
    .expect("write native window icon");
    println!("cargo:rerun-if-changed=../../packaging/windows.manifest");
    println!("cargo:rerun-if-changed=../../assets/icons/idrug.ico");
    let flags = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../assets/flags");
    println!("cargo:rerun-if-changed=../../assets/flags");
    let mut paths: Vec<_> = std::fs::read_dir(flags)
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect();
    paths.sort();
    let mut table = String::from("match code {");
    for path in paths
        .iter()
        .filter(|p| p.extension().is_some_and(|ext| ext == "svg"))
    {
        let code = path.file_stem().unwrap().to_str().unwrap();
        table.push_str(&format!(
            "{code:?} => Some(include_bytes!({path:?}).as_slice()),"
        ));
    }
    table.push_str("_ => None }");
    std::fs::write(
        PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("flags.rs"),
        table,
    )
    .unwrap();
    let target = std::env::var("TARGET").unwrap_or_default();
    if !target.contains("windows-gnu") {
        return;
    }
    let root = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("manifest"))
        .join("../..")
        .canonicalize()
        .expect("workspace");
    let out = PathBuf::from(std::env::var("OUT_DIR").expect("out dir"));
    let windres = root.join("toolchains/mingw/usr/bin/x86_64-w64-mingw32-windres");
    let gcc = root.join("toolchains/mingw/usr/bin/x86_64-w64-mingw32-gcc-win32");
    let quote = |p: PathBuf| p.to_string_lossy().replace('\\', "/");
    let version = std::env::var("CARGO_PKG_VERSION").expect("version");
    let version_tuple = format!("{},0", version.replace('.', ","));
    let content = format!(
        r#"1 24 "{}"
101 ICON "{}"
1 VERSIONINFO
FILEVERSION {version_tuple}
PRODUCTVERSION {version_tuple}
FILEOS 0x40004
FILETYPE 1
BEGIN
 BLOCK "StringFileInfo"
 BEGIN
  BLOCK "040904B0"
  BEGIN
   VALUE "CompanyName", "iDRUG\0"
   VALUE "FileDescription", "iDRUG Connections\0"
   VALUE "FileVersion", "{version}\0"
   VALUE "ProductName", "iDRUG Connections\0"
   VALUE "ProductVersion", "{version}\0"
  END
 END
 BLOCK "VarFileInfo"
 BEGIN
  VALUE "Translation", 0x409, 1200
 END
END
"#,
        quote(root.join("packaging/windows.manifest")),
        quote(root.join("assets/icons/idrug.ico"))
    );
    let rc = out.join("application.rc");
    let object = out.join("application.o");
    std::fs::write(&rc, content).expect("write resource");
    let command = if windres.exists() {
        windres
    } else {
        PathBuf::from("windres")
    };
    let mut compiler = Command::new(command);
    compiler.args(["--input-format=rc", "--output-format=coff"]);
    if gcc.exists() {
        compiler.arg("--preprocessor").arg(gcc).args([
            "--preprocessor-arg=-E",
            "--preprocessor-arg=-xc",
            "--preprocessor-arg=-DRC_INVOKED",
        ]);
    }
    let result = compiler
        .arg("-i")
        .arg(rc)
        .arg("-o")
        .arg(&object)
        .status()
        .expect("Windows GNU build requires windres (tools/build-windows-runtime.sh)");
    assert!(result.success(), "Windows resources failed");
    println!("cargo:rustc-link-arg={}", object.display());
}
