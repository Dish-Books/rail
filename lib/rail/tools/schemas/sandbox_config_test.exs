defmodule Rail.Tools.Schemas.SandboxConfigTest do
  use ExUnit.Case, async: true

  alias Rail.Tools.Schemas.SandboxConfig
  alias Rail.Tools.Schemas.SandboxContainer

  test "Rail's own file asks for its Postgres, with what each engine needs to run and check it" do
    assert {:ok, %SandboxConfig{containers: [postgres]}} = SandboxConfig.parse(File.read!(".rail/sandbox.yml"))

    assert %SandboxContainer{
             name: "postgres",
             image: "pgvector/pgvector:pg17-trixie",
             command: nil,
             args: ["postgres", "-c", "listen_addresses=localhost", "-c", "max_connections=200"],
             env: %{"POSTGRES_PASSWORD" => "postgres"},
             volumes: ["/var/lib/postgresql/data"],
             ports: [5432],
             ready: ["pg_isready", "-q", "-h", "127.0.0.1", "-U", "postgres"]
           } = postgres
  end

  test "an empty file, or one with no containers, asks for none" do
    assert {:ok, %SandboxConfig{containers: []}} = SandboxConfig.parse("")
    assert {:ok, %SandboxConfig{containers: []}} = SandboxConfig.parse("containers: []\n")
  end

  test "a container needs only a name and an image, and env YAML reads as numbers is taken as text" do
    text = """
    containers:
      - name: gotenberg
        image: gotenberg/gotenberg:8
        env: {API_PORT: 3001, CHROMIUM_DISABLE_JAVASCRIPT: true}
    """

    assert {:ok, %SandboxConfig{containers: [gotenberg]}} = SandboxConfig.parse(text)

    assert %SandboxContainer{
             command: nil,
             args: nil,
             ready: nil,
             volumes: [],
             env: %{"API_PORT" => "3001", "CHROMIUM_DISABLE_JAVASCRIPT" => "true"}
           } = gotenberg
  end

  test "refuses a file it cannot run, naming the container and what is wrong" do
    for {text, message} <- [
          {"containers: [", "not YAML: "},
          {"- postgres\n", "not a map with containers"},
          {"services: []\n", ~s(keys Rail does not know: "services")},
          {"containers: {postgres: {}}\n", "containers is not a list"},
          {"containers: [postgres]\n", "container 1 is not a map of name, image and the rest"},
          {"containers: [{name: pg}]\n", "container pg image can't be blank"},
          {"containers: [{image: x}]\n", "container 1 name can't be blank"},
          {"containers: [{name: Postgres_DB, image: x}]\n", "container Postgres_DB name must be lowercase"},
          {"containers: [{name: browser, image: x}]\n", "container browser name is Rail's own"},
          {"containers: [{name: pg, image: x, restart: always}]\n",
           ~s(container pg has keys Rail does not know: "restart")},
          {"containers: [{name: pg, image: x, ports: [0, 5432]}]\n", "container pg ports must be from 1 to 65535, not 0"},
          {"containers: [{name: pg, image: x, ports: [5432]}, {name: pg2, image: y, ports: [5432]}]\n",
           "names port 5432 twice"},
          {"containers: [{name: pg, image: x, command: pg}]\n", "container pg command is invalid"},
          {"containers: [{name: pg, image: x, ready: []}]\n", "container pg ready is empty"},
          {"containers: [{name: pg, image: x, volumes: [data]}]\n",
           "container pg volumes must be absolute paths, not data"},
          {"containers: [{name: pg, image: x, volumes: [/d, /d]}]\n", "container pg volumes names a path twice"},
          {"containers: [{name: pg, image: x}, {name: pg, image: y}]\n", "names the container pg twice"}
        ] do
      assert {:error, error} = SandboxConfig.parse(text)
      assert String.starts_with?(error, message), "#{inspect(text)} gave #{inspect(error)}"
    end
  end
end
