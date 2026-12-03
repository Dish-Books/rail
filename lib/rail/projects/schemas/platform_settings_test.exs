defmodule Rail.Projects.Schemas.PlatformSettingsTest do
  use Rail.DataCase, async: true

  alias Rail.Projects.Schemas.PlatformSettings

  test "the env is edited one NAME=value to a line, and anything that is no variable is refused" do
    changeset =
      PlatformSettings.changeset(%PlatformSettings{}, %{"platform" => "ios", "env" => " DEVELOPER_DIR = /X \n\n"})

    assert %{changes: %{env: %{"DEVELOPER_DIR" => "/X"}}, valid?: true} = changeset

    refused =
      PlatformSettings.changeset(%PlatformSettings{}, %{
        "platform" => "android",
        "env" => "JAVA_HOME\n1BAD=x",
        "setup_script" => "../outside.sh"
      })

    assert %{
             env: ["each line is NAME=value"],
             setup_script: ["must be a path inside the repository"]
           } = errors_on(refused)

    assert PlatformSettings.platforms() == [:ios, :android]
  end
end
