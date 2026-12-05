from pathlib import Path


def main() -> None:
    root_gradle = Path("android/build.gradle")
    if root_gradle.exists():
        root_txt = root_gradle.read_text(encoding="utf-8")
        subprojects_block = (
            "\nsubprojects {\n"
            "    afterEvaluate { project ->\n"
            "        if (project.hasProperty('android')) {\n"
            "            project.android {\n"
            "                if (compileSdkVersion == null) {\n"
            "                    compileSdkVersion 35\n"
            "                }\n"
            "            }\n"
            "        }\n"
            "    }\n"
            "}\n"
        )
        if "subprojects {" not in root_txt:
            root_gradle.write_text(root_txt + subprojects_block, encoding="utf-8")

    app_gradle = Path("android/app/build.gradle")
    if app_gradle.exists():
        app_txt = app_gradle.read_text(encoding="utf-8")
        app_txt = app_txt.replace("minSdkVersion flutter.minSdkVersion", "minSdk 24")
        app_txt = app_txt.replace("minSdk flutter.minSdkVersion", "minSdk 24")
        app_txt = app_txt.replace("compileSdk flutter.compileSdkVersion", "compileSdk 35")
        app_txt = app_txt.replace("targetSdk flutter.targetSdkVersion", "targetSdk 35")
        app_gradle.write_text(app_txt, encoding="utf-8")


if __name__ == "__main__":
    main()
