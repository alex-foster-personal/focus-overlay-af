# Security

Please report vulnerabilities privately: open this repository's **Security** tab on GitHub and choose **Report a vulnerability**. Do not open a public issue for them.

Areas of interest:

- The control socket in the state directory (who can send it commands).
- Anything interpolated into AppleScript, in particular the task id used to reorder Today.
- Task titles or notes reaching logs or other places they should not.
