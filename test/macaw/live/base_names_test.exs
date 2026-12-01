defmodule Macaw.Live.BaseNamesTest do
  # What every Macaw package shares is macaw_base's (dco-tek/macaw/macaw#478 step 3, #140,
  # #141, spec/00 §3): names, vocabularies, faults, version lines, the digest and optional
  # callbacks moved out of macaw_layers, and the document's digest and encoding are
  # `Macaw.Base.Encoding`'s. No file of the runtime names them where they were.
  use ExUnit.Case, async: true

  @moved "(Names|Vocabulary|Fault|Version|Digest|Callback)"

  @old [
    # layers' Fault by its full name, and the like.
    Regex.compile!("Macaw\\.Layers\\.#{@moved}\\b"),
    # layers' Fault among an alias's braces, and the like.
    Regex.compile!("Macaw\\.Layers\\.\\{[^}]*\\b#{@moved}\\b"),
    # The layers document's digest and encoding.
    ~r/Layers\.Document\.(digest|encode|encoding_version)\b/
  ]

  @tag verifies: ["spec/00-overview.md#live-overview-base-names"]
  test "no file of lib/ or test/ names macaw_layers' Names, Vocabulary, Fault, Version, Digest or Callback, or its document's digest or encode: what every package shares is macaw_base's" do
    found =
      for path <- Path.wildcard("{lib,test}/**/*.{ex,exs,heex}"),
          {line, n} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Enum.any?(@old, &Regex.match?(&1, line)),
          do: "#{path}:#{n}: #{String.trim(line)}"

    assert found == [], "old names of moved modules:\n" <> Enum.join(found, "\n")
  end
end
