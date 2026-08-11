# Project Instructions

## General workflow

After completing ANY task that modifies application source code,
resources, project configuration, dependencies, or build settings:

1. Build the application and verify that it compiles successfully.
2. Run the project's normal tests, if applicable.
3. Increment the iOS build number.
4. Create an Archive using the Release configuration.
5. Upload the resulting archive to App Store Connect / TestFlight.
6. Verify that the upload completed successfully before considering
   the task complete.

Do not wait for the user to explicitly request a TestFlight upload.
A successful TestFlight upload is part of the normal definition of
"task complete" for this repository.

If the change does not affect the application, such as modifying
documentation only, do not create or upload a new build.

If the build, archive, signing, or upload fails:
- Diagnose and fix the problem when reasonably possible.
- Do not report the coding task as fully complete unless the final
  build/archive/upload workflow has either succeeded or you clearly
  identify the blocker.