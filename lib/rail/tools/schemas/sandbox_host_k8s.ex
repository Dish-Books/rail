defmodule Rail.Tools.Schemas.SandboxHostK8s do
  @moduledoc """
  Where a k8s host's sandboxes go in its cluster, and what they run: its namespace, the node pool they are held to,
  the images the cluster pulls, the address its pods dial Rail on, and the size of each sandbox's disks.
  docs/k8s-host.md.
  """
  use Rail.Schema

  # A name the API takes for a namespace or a storage class: DNS-1123, lowercase.
  @dns_label ~r/^[a-z0-9]([-a-z0-9]*[a-z0-9])?$/
  # `key=value`, a label's key as the API takes it, with an optional prefix.
  @label ~r/^([a-z0-9]([-a-z0-9.]*[a-z0-9])?\/)?[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?=[A-Za-z0-9]([-A-Za-z0-9_.]*[A-Za-z0-9])?$/
  @effects ["NoSchedule", "PreferNoSchedule", "NoExecute"]
  @arches ["arm64", "amd64"]
  @arch_label "kubernetes.io/arch"

  @primary_key false
  embedded_schema do
    field :namespace, :string, default: "rail-sandboxes"
    # The kubeconfig context to use, nil for its current one; ignored in-cluster.
    field :context, :string
    # `key=value`: the label of the node pool's nodes, which sandboxes are held to and capacity is read from.
    field :node_selector, :string
    # `key=value:Effect`: the taint the pool's nodes carry, which sandboxes tolerate.
    field :taint, :string
    # The pool's CPUs, `arm64` or `amd64`: every image a pod runs must have a variant for it.
    field :arch, :string, default: "arm64"
    # Rail's sandbox image as the cluster pulls it, for a project that names none of its own and for each browser.
    field :image, :string
    # An image with `rail-runner` at `/rail-runner` and a `cp`, built from Rail's own commit (`--target runner-image`).
    field :runner_image, :string
    # Where a pod's runner dials Rail: its socket's listener on the VM's private address.
    field :sandbox_url, :string
    field :storage_class, :string
    field :disk_gb, :integer, default: 50
    field :scratch_gb, :integer, default: 10
    # What each sandbox's runner asks the scheduler for in memory, or more when its first command reserves more.
    field :memory_gb, :integer, default: 4
  end

  @fields [
    :namespace,
    :context,
    :node_selector,
    :taint,
    :arch,
    :image,
    :runner_image,
    :sandbox_url,
    :storage_class,
    :disk_gb,
    :scratch_gb,
    :memory_gb
  ]

  def changeset(settings, attrs) do
    settings
    |> cast(attrs, @fields)
    |> then(
      &Enum.reduce(@fields -- [:disk_gb, :scratch_gb, :memory_gb], &1, fn field, cs ->
        update_change(cs, field, fn v -> trim(v) end)
      end)
    )
    |> validate_required([
      :namespace,
      :node_selector,
      :arch,
      :image,
      :runner_image,
      :sandbox_url,
      :disk_gb,
      :scratch_gb,
      :memory_gb
    ])
    |> validate_inclusion(:arch, @arches, message: "is arm64 or amd64")
    |> validate_format(:namespace, @dns_label, message: "is a lowercase name of letters, digits and dashes")
    |> validate_format(:storage_class, @dns_label, message: "is a lowercase name of letters, digits and dashes")
    |> validate_format(:node_selector, @label, message: "is key=value, such as cloud.google.com/gke-nodepool=rail")
    |> validate_change(:taint, fn :taint, taint ->
      if taint?(taint), do: [], else: [taint: "is key=value:NoSchedule, or empty for none"]
    end)
    |> validate_format(:sandbox_url, ~r{^wss?://[^/\s]+/sandbox/socket$},
      message: "is ws://<address>:4001/sandbox/socket"
    )
    |> validate_number(:disk_gb, greater_than: 0, less_than_or_equal_to: 1000)
    |> validate_number(:scratch_gb, greater_than: 0, less_than_or_equal_to: 1000)
    |> validate_number(:memory_gb, greater_than: 0, less_than_or_equal_to: 512)
  end

  @doc "The node selector as the pod spec takes it: the pool's label and its CPUs' architecture."
  def node_selector(%__MODULE__{node_selector: selector, arch: arch}) do
    [key, value] = String.split(selector, "=", parts: 2)
    %{key => value, @arch_label => arch}
  end

  @doc "The same as a label selector, for listing the pool's nodes."
  def label_selector(%__MODULE__{node_selector: selector, arch: arch}), do: "#{selector},#{@arch_label}=#{arch}"

  @doc """
  The tolerations a pod needs on the pool, as the pod spec takes them: of the pool's own taint, if it has one, and on
  arm64 of the `kubernetes.io/arch=arm64:NoSchedule` taint GKE puts on every Arm node.
  """
  def tolerations(%__MODULE__{taint: taint, arch: arch}) do
    arm = if arch == "arm64", do: [toleration("#{@arch_label}=arm64:NoSchedule")], else: []
    if taint in [nil, ""], do: arm, else: [toleration(taint) | arm]
  end

  defp toleration(taint) do
    [label, effect] = String.split(taint, ":", parts: 2)
    [key, value] = String.split(label, "=", parts: 2)
    %{"key" => key, "operator" => "Equal", "value" => value, "effect" => effect}
  end

  defp trim(text) when is_binary(text), do: String.trim(text)
  defp trim(nil), do: nil

  defp taint?(taint) do
    case String.split(taint, ":", parts: 2) do
      [label, effect] -> effect in @effects and Regex.match?(@label, label)
      _malformed -> false
    end
  end
end
