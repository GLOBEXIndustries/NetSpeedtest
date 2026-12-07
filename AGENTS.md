# Project Instructions

## Git hosting

Use the public GitHub repository configured as `origin` as the only Git remote
for this project. Fetch and push through `origin`.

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

## Change reporting

After completing any change to application source code, resources, project configuration, dependencies, or build settings, provide a clear explanation of:

1. What specifically changed, including the relevant files and behavior.
2. How the change works.
3. Why this approach is believed to be the best way to address the task, including any important tradeoffs or alternatives considered.

For any change that fixes a bug, problem, or undesired behavior, also explain:

1. The likely root cause.
2. How the bug or undesired behavior was occurring before the change.
3. How the fix prevents or corrects that behavior.
4. Why the chosen fix is preferred over other reasonable approaches.

Clearly distinguish confirmed findings from assumptions or hypotheses. If the root cause could not be conclusively verified, say so and explain the evidence supporting the proposed fix.
