defmodule Rail.Tools.Schemas.SandboxContainerTest do
  use ExUnit.Case, async: true

  alias Rail.Tools.Schemas.SandboxContainer

  test "the file is .rail/sandbox.yml" do
    assert SandboxContainer.path() == ".rail/sandbox.yml"
  end

  test "takes every field a container may ask for" do
    yaml = """
    containers:
      - name: postgres
        image: pgvector/pgvector:pg17-trixie
        command: [docker-entrypoint.sh]
        args: ["-c", "listen_addresses=localhost", 5]
        env: {POSTGRES_PASSWORD: postgres, PGPORT: 5432}
        data: /var/lib/postgresql/data
        cpu: 0.25
        memory: 512Mi
        ready: {tcp: 5432}
      - name: redis
        image: redis:7
        ready: {exec: [redis-cli, ping]}
    """

    assert {:ok,
            [
              %SandboxContainer{
                name: "postgres",
                image: "pgvector/pgvector:pg17-trixie",
                command: ["docker-entrypoint.sh"],
                args: ["-c", "listen_addresses=localhost", "5"],
                env: %{"POSTGRES_PASSWORD" => "postgres", "PGPORT" => "5432"},
                data: "/var/lib/postgresql/data",
                cpu: 0.25,
                memory: "512Mi",
                ready: {:tcp, 5432}
              },
              %SandboxContainer{name: "redis", image: "redis:7", ready: {:exec, ["redis-cli", "ping"]}}
            ]} = SandboxContainer.parse(yaml)
  end

  test "a container that says only its name and image gets the defaults" do
    assert {:ok,
            [
              %SandboxContainer{
                command: nil,
                args: nil,
                env: %{},
                data: nil,
                cpu: 0.1,
                memory: "256Mi",
                ready: nil
              }
            ]} = SandboxContainer.parse("containers:\n  - {name: mail, image: mailpit:1}\n")
  end

  test "a memory written as a bare number is taken as bytes" do
    assert {:ok, [%SandboxContainer{memory: "536870912"}]} =
             SandboxContainer.parse("containers:\n  - {name: mail, image: mailpit:1, memory: 536870912}\n")
  end

  test "an empty file asks for no containers" do
    assert {:ok, []} = SandboxContainer.parse("")
    assert {:ok, []} = SandboxContainer.parse("# nothing yet\n")
  end

  test "a file with no containers asks for none" do
    assert {:ok, []} = SandboxContainer.parse("containers:\n")
    assert {:ok, []} = SandboxContainer.parse("containers: []\n")
  end

  test "a file that is not YAML is refused" do
    assert {:error, ".rail/sandbox.yml is not valid YAML."} = SandboxContainer.parse("containers: [nope")
  end

  test "a file holding anything beside its containers list is refused" do
    for yaml <- ["containers: {}\n", "containers: []\nservices: []\n", "- name: postgres\n", "just text\n"] do
      assert {:error, ".rail/sandbox.yml must hold only a `containers` list."} = SandboxContainer.parse(yaml)
    end
  end

  test "a container that is not a map is refused" do
    assert {:error, ".rail/sandbox.yml has a container that is not a map."} =
             SandboxContainer.parse("containers:\n  - postgres\n")
  end

  test "a container asking for a field it may not have is refused, naming it" do
    assert {:error, ".rail/sandbox.yml asks for privileged, which it may not."} =
             SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, privileged: true}\n")
  end

  test "a container needs a short lowercase name that is not one of Rail's" do
    for name <- ["Postgres", "-pg", "pg-", "a_b", 5, String.duplicate("a", 43)] do
      assert {:error, ".rail/sandbox.yml has a container whose name is not a short lowercase name."} =
               SandboxContainer.parse(Jason.encode!(%{"containers" => [%{"name" => name, "image" => "pg:17"}]}))
    end

    assert {:error, ".rail/sandbox.yml has a container whose name is not a short lowercase name."} =
             SandboxContainer.parse("containers:\n  - {image: pg:17}\n")

    for name <- ["runner", "browser", "prepare"] do
      assert {:error, ".rail/sandbox.yml names a container " <> ^name <> ", which is Rail's."} =
               SandboxContainer.parse("containers:\n  - {name: #{name}, image: pg:17}\n")
    end
  end

  test "a container needs an image" do
    assert {:error, ".rail/sandbox.yml has pg with no image."} = SandboxContainer.parse("containers:\n  - {name: pg}\n")

    assert {:error, ".rail/sandbox.yml has pg with no image."} =
             SandboxContainer.parse(~s(containers:\n  - {name: pg, image: ""}\n))
  end

  test "two containers may not share a name" do
    assert {:error, ".rail/sandbox.yml names a container twice."} =
             SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17}\n  - {name: pg, image: pg:16}\n")
  end

  test "a command or args must be a list of strings" do
    assert {:error, ".rail/sandbox.yml has pg's command not as a list."} =
             SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, command: postgres}\n")

    assert {:error, ".rail/sandbox.yml has pg's args with something that is not a string."} =
             SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, args: [{a: b}]}\n")
  end

  test "an env must be a map of strings" do
    assert {:error, ".rail/sandbox.yml has pg's env not as a map."} =
             SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, env: [A=b]}\n")

    assert {:error, ".rail/sandbox.yml has pg's env with a value that is not a string."} =
             SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, env: {A: [b]}}\n")
  end

  test "a container's data must be an absolute path" do
    assert {:error, ".rail/sandbox.yml has pg's data not as an absolute path."} =
             SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, data: pgdata}\n")
  end

  test "a cpu must be a positive number of CPUs" do
    for cpu <- ["0", "-1", "lots"] do
      assert {:error, ".rail/sandbox.yml has pg's cpu not as a number of CPUs."} =
               SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, cpu: #{cpu}}\n")
    end
  end

  test "a memory must be a quantity" do
    for memory <- ["lots", "512MB", "[1]"] do
      assert {:error, ".rail/sandbox.yml has pg's memory not as a quantity like 512Mi."} =
               SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, memory: #{memory}}\n")
    end
  end

  test "a ready check is a port or a command" do
    for ready <- ["{tcp: http}", "{http: /}", "{tcp: 1, exec: [a]}", "yes"] do
      assert {:error, ".rail/sandbox.yml has pg's ready as neither {tcp: port} nor {exec: [command]}."} =
               SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, ready: #{ready}}\n")
    end

    for ready <- ["{exec: []}", "{exec: pg_isready}", "{exec: [{a: b}]}"] do
      assert {:error, ".rail/sandbox.yml has pg's ready exec with no command."} =
               SandboxContainer.parse("containers:\n  - {name: pg, image: pg:17, ready: #{ready}}\n")
    end
  end
end
