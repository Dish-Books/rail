defmodule Rail.Tools.Schemas.SandboxHostTest do
  use Rail.DataCase, async: true

  alias Rail.Tools.Schemas.SandboxHost
  alias Rail.Tools.Schemas.SandboxHostK8s

  test "a new host needs an engine, a name, a way in and a platform" do
    changeset = SandboxHost.create_changeset(%SandboxHost{connection: nil}, %{"name" => " ", "platforms" => [""]})

    assert %{
             engine: ["can't be blank"],
             name: ["can't be blank"],
             platforms: ["pick at least one"],
             connection: ["can't be blank"]
           } = errors_on(changeset)
  end

  test "names and client IDs are trimmed, and the blank a form sends beside its boxes is dropped" do
    changeset =
      SandboxHost.create_changeset(%SandboxHost{}, %{
        "engine" => "mac",
        "name" => "  dishbooks-mac-mini  ",
        "platforms" => ["", "ios", "android"],
        "access_client_id" => " abc.access "
      })

    assert changeset.valid?

    assert %{name: "dishbooks-mac-mini", platforms: [:ios, :android], access_client_id: "abc.access", connection: :access} =
             Ecto.Changeset.apply_changes(changeset)
  end

  test "an engine stays as it was made" do
    host = %SandboxHost{engine: :mac, name: "dishbooks-mac-mini", platforms: [:ios], connection: :access}
    refute Map.has_key?(SandboxHost.changeset(host, %{"engine" => "k8s"}).changes, :engine)
  end

  test "a Mac or a k8s host that is not removed takes sandboxes" do
    assert SandboxHost.placeable?(%SandboxHost{engine: :mac})
    refute SandboxHost.placeable?(%SandboxHost{engine: :mac, removed_at: DateTime.utc_now()})
    assert SandboxHost.placeable?(%SandboxHost{engine: :k8s})
    refute SandboxHost.placeable?(%SandboxHost{engine: :k8s, removed_at: DateTime.utc_now()})
    refute SandboxHost.placeable?(%SandboxHost{})
    assert SandboxHost.engines() == [:mac, :k8s]
    assert SandboxHost.platforms() == [:web, :ios, :android]
    assert SandboxHost.connections() == [:access, :private]
  end

  test "a k8s host runs web over a private connection, in a namespace and node pool it names, with its images" do
    changeset =
      SandboxHost.create_changeset(%SandboxHost{}, %{
        "engine" => "k8s",
        "name" => "gke",
        "platforms" => ["web", "ios"],
        "connection" => "access",
        "k8s" => %{"namespace" => "Rail Sandboxes", "node_selector" => "pool", "taint" => "a=b:Sometimes"}
      })

    assert %{
             platforms: ["is web only on a k8s host: its pods run Linux"],
             connection: ["is private for a k8s host: its pods dial Rail directly"],
             k8s: %{
               namespace: ["is a lowercase name of letters, digits and dashes"],
               node_selector: ["is key=value, such as cloud.google.com/gke-nodepool=rail"],
               taint: ["is key=value:NoSchedule, or empty for none"],
               image: ["can't be blank"],
               runner_image: ["can't be blank"],
               sandbox_url: ["can't be blank"]
             }
           } = errors_on(changeset)

    assert %{k8s: ["can't be blank"]} =
             errors_on(SandboxHost.create_changeset(%SandboxHost{}, %{"engine" => "k8s", "name" => "gke"}))

    assert %{
             k8s: %{
               taint: ["is key=value:NoSchedule, or empty for none"],
               sandbox_url: [_url],
               disk_gb: [_more],
               arch: ["is arm64 or amd64"]
             }
           } =
             errors_on(
               SandboxHost.create_changeset(%SandboxHost{}, %{
                 "engine" => "k8s",
                 "k8s" => %{"taint" => "no-effect", "sandbox_url" => "http://rail/", "disk_gb" => "0", "arch" => "x86"}
               })
             )

    changeset =
      SandboxHost.create_changeset(%SandboxHost{}, %{
        "engine" => "k8s",
        "name" => "gke",
        "platforms" => ["web"],
        "connection" => "private",
        "k8s" => %{
          "namespace" => " rail-sandboxes ",
          "node_selector" => "cloud.google.com/gke-nodepool=rail-sandboxes",
          "taint" => "",
          "image" => "registry/rail-sandbox:1",
          "runner_image" => "registry/rail-runner:1",
          "sandbox_url" => "ws://10.128.0.2:4001/sandbox/socket"
        }
      })

    assert changeset.valid?

    assert %SandboxHost{k8s: %{namespace: "rail-sandboxes", taint: nil, disk_gb: 50, scratch_gb: 10} = k8s} =
             Ecto.Changeset.apply_changes(changeset)

    # An arm64 pool's nodes carry GKE's own taint for it, which every pod tolerates, with or without the pool's.
    assert %SandboxHostK8s{arch: "arm64", memory_gb: 4} = k8s

    assert SandboxHostK8s.tolerations(k8s) == [
             %{"key" => "kubernetes.io/arch", "operator" => "Equal", "value" => "arm64", "effect" => "NoSchedule"}
           ]

    assert SandboxHostK8s.label_selector(k8s) == "cloud.google.com/gke-nodepool=rail-sandboxes,kubernetes.io/arch=arm64"

    # A taint cleared on edit is none.
    tainted = %{k8s | taint: "railai.dev/sandboxes=true:NoSchedule"}
    assert %{taint: nil} = tainted |> SandboxHostK8s.changeset(%{"taint" => ""}) |> Ecto.Changeset.apply_changes()

    assert SandboxHostK8s.node_selector(k8s) == %{
             "cloud.google.com/gke-nodepool" => "rail-sandboxes",
             "kubernetes.io/arch" => "arm64"
           }

    refute SandboxHost.control_socket?(%SandboxHost{engine: :k8s})
    assert SandboxHost.control_socket?(%SandboxHost{engine: :mac})
  end
end
