@echo off
cd /d "%~dp0engine"
rem The engine's flint-player and flint, built with the packages flint.toml
rem lists and nothing else (Flint #1335); flint finds flint.toml above engine\.
rem The flint already built does the build. When there is none, or it can't
rem (one from before `build`, or an older engine's that refuses this engine's
rem package.toml tables, as aba430a1 does 78a28e64's), cargo makes one with
rem no package and the build options `flint build` keeps (sound, gamepad,
rem dialogs; the sound card's option was `audio` before Flint #1619 gave that
rem name to a package). A real compile error is therefore reported twice.
rem Both run here in engine\, whose .cargo\config.toml cargo reads only from
rem here: from the game's root every crate would build a second time.
target\release\flint.exe build --release
if errorlevel 1 (
    echo The flint in target\ can't build this engine: bootstrapping one with cargo.
    cargo run --release -p flint-cli --no-default-features --features sound,gamepad,dialogs -- build --release
)
if errorlevel 1 goto :build_failed
rem Again, with the flint just built. The first pass planned with whichever
rem flint was there, and after an engine pull that is the old engine's, whose
rem plan can name options the new engine has renamed (`audio` above). When
rem the first flint was current this pass has nothing to do (about 1 s).
target\release\flint.exe build --release
if errorlevel 1 goto :build_failed
rem On PATH: the pair just built. `cargo install --path` would build them
rem again with every package, so they are copied instead.
set BIN=%USERPROFILE%\.cargo\bin
if defined CARGO_HOME set BIN=%CARGO_HOME%\bin
copy /y target\release\flint-player.exe "%BIN%\" >nul
if errorlevel 1 goto :install_failed
copy /y target\release\flint.exe "%BIN%\" >nul
if errorlevel 1 goto :install_failed
echo Build and install successful.
exit /b 0
:build_failed
echo Build failed!
exit /b 1
:install_failed
echo Install to PATH failed!
exit /b 1
