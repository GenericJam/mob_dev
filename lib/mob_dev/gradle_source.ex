defmodule MobDev.GradleSource do
  @moduledoc """
  Helpers for reading Gradle build scripts (Groovy or Kotlin DSL) as text,
  shared by the doctor checks that inspect an app's Android build
  (`MobDev.KotlinGradlePlugin`, `MobDev.TargetSdk`).
  """

  @doc """
  `content` with its `//` line comments and `/* … */` block comments removed.

  Quoted strings are matched first and kept, so `'META-INF/*'` doesn't open a
  block comment and `'file:///…'` isn't cut at `//`. A block comment leaves its
  line breaks behind, so text after it stays at the start of its own line for
  `^`-anchored patterns.
  """
  @spec strip_comments(String.t()) :: String.t()
  def strip_comments(content) do
    "\"(?:\\\\.|[^\"\\\\\\n])*\"|'(?:\\\\.|[^'\\\\\\n])*'|(?s:/\\*.*?\\*/)|//[^\\n]*"
    |> Regex.compile!()
    |> Regex.replace(content, fn
      "/*" <> _ = block -> String.duplicate("\n", length(String.split(block, "\n")) - 1)
      "//" <> _ -> ""
      string -> string
    end)
  end
end
