# Study Relay

Study Relay is a compact macOS desktop widget for tracking goals and their next steps. Each goal has a checklist and a progress bar. Open a goal and check off steps right from the desktop.

Set your own photo as the widget background. Study Relay adjusts the text and overlay to keep the picture visible and the labels readable. The app also makes it easy to move course materials from GitHub to Kaggle.

![Study Relay widget showing goals and a checklist over a photo](docs/widget.png)

## Run on your Mac

Use macOS 14 or later and install Xcode. You can build and run the widget with a free Apple Account.

- In Xcode, open **Settings → Accounts** and sign in with your Apple Account. Select your **Personal Team**, open **Manage Certificates**, and add an **Apple Development** certificate.
- In the repository, build and open the app:

  ```sh
  bash build.sh --sign-local
  open "artifacts/Study Relay.app"
  ```

- On the desktop, open **Edit Widgets**, search for **Study Relay**, and add the progress widget.

The app and widget are signed with the same certificate so they can share goals. To try the app window without an Apple Account, run `bash build.sh`.

## Course notebooks

Imports stay on your Mac. Companion files can travel with the notebooks as private Kaggle datasets.

![Study Relay showing a notebook and its companion files before upload](docs/notebooks.png)

- Install the [Kaggle CLI](https://github.com/Kaggle/kaggle-cli) and connect your account in **Study Relay → Settings**. If you have `uv`, Settings can install the CLI.
- In **Notebooks**, paste a GitHub folder URL or choose a local notebook. Pick a destination before importing from GitHub.
- Review the names and companion files, then select **Загрузить выбранные**. The subfolder checkbox includes nested files. Kaggle saves the notebooks privately without running their cells.
