use std::{path::PathBuf, process::Command};
fn main() {
    println!("cargo:rerun-if-changed=../../packaging/windows.manifest");
    println!("cargo:rerun-if-changed=../../assets/icons/idrug.ico");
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
   VALUE "FileDescription", "iDRUG Connections Rust\0"
   VALUE "FileVersion", "{version}\0"
   VALUE "ProductName", "iDRUG Connections Rust\0"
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
