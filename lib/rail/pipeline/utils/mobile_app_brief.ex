defmodule Rail.Pipeline.Utils.MobileAppBrief do
  @moduledoc false

  @doc """
  How an agent that has just been told to start the app's server runs an iOS or Android change instead, judged from
  the change until Rail records a task's platforms.
  """
  def mobile_app_brief do
    "When the change reaches iOS or Android, judged from the ticket, the plan and the diff, start the project's API server that same way instead of `pnpm dev`, then call `mac_connect` to borrow the Mac: Xcode, the Android SDK and the simulators are there, and your pod has none of them. Copy your checkout over with `rsync -a --delete -e 'ssh -F /tmp/rail-mac/config' ./ mac:<your checkout's path>/`, build there with `ssh -F /tmp/rail-mac/config mac '<command>'`, and carry the server's port to the Mac with `ssh -F /tmp/rail-mac/config mac -f -N -R PORT:127.0.0.1:PORT`, where PORT is the port the server answers on, so the app reaches it on `http://localhost:PORT`. An Android emulator's own `localhost` is the emulator, so run `adb reverse tcp:PORT tcp:PORT` on the Mac before you open the app there. Call `mac_release` once you are done, so another task can use the Mac."
  end
end
