{
  description = "TECHO5 Panel dev shell: build the APK and run it on an Android emulator (tools/dev.sh)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "aarch64-darwin" "x86_64-darwin" "aarch64-linux" "x86_64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs {
        inherit system;
        # The Android SDK is unfree and has its own licence; this accepts it.
        config = { allowUnfree = true; android_sdk.accept_license = true; };
      }));
    in
    {
      devShells = forAllSystems (pkgs:
        let
          # The emulator image's ABI matches the host, so it runs without translation.
          abi = if pkgs.stdenv.hostPlatform.isAarch64 then "arm64-v8a" else "x86_64";
          android = pkgs.androidenv.composeAndroidPackages {
            # The versions tools/build-apk.sh wants (NDK_VERSION there, and platform/build-tools 34).
            platformVersions = [ "34" ];
            buildToolsVersions = [ "34.0.0" ];
            includeNDK = true;
            ndkVersions = [ "28.2.13676358" ];
            includeEmulator = true;
            includeSystemImages = true;
            # The plain AOSP image: the smallest, and it allows `adb root`, which tools/dev.sh echod needs.
            systemImageTypes = [ "default" ];
            abiVersions = [ abi ];
          };
          sdk = "${android.androidsdk}/libexec/android-sdk";
        in
        {
          default = pkgs.mkShell {
            packages = [ android.androidsdk pkgs.jdk17_headless pkgs.go pkgs.python3 pkgs.socat pkgs.git ];
            ANDROID_SDK_ROOT = sdk;
            ANDROID_HOME = sdk;
            ANDROID_NDK_ROOT = "${sdk}/ndk/28.2.13676358";
            DEV_ABI = abi;
          };
        });
    };
}
