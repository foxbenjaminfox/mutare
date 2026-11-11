defmodule Mutare.Changes do
  @moduledoc """
  Source *lines* changed versus a git ref — the basis for `mix mutare --since`,
  the CI mode that mutation-tests only what a branch touched.

  Scoping is per-line, not per-file: a one-line edit to a large module mutates
  only that line, not the whole file. The changed lines are fed to `:only_lines`
  (the same site filter `--line` uses), so a `--since` run and a `--line` run
  share all the downstream machinery.

  "Changed" means what the branch changed: lines differing between the working
  tree and the point where `HEAD` forked from the ref (their merge base), plus
  every line of an untracked `.ex` file. Commits the ref gained after the fork are
  not the branch's changes and are not included.
  """

  # Hunk header: `@@ -<old_start>[,<old_count>] +<new_start>[,<new_count>] @@`.
  # A missing count means 1 (git omits `,1`); an explicit `,0` means the side
  # contributes no lines (a pure insertion or deletion). Named captures return
  # "" for the absent optional counts, which `count/1` reads as 1.
  @hunk ~r/^@@ -(?<os>\d+)(?:,(?<oc>\d+))? \+(?<ns>\d+)(?:,(?<nc>\d+))? @@/

  @doc """
  Lines changed under `root` versus `ref`, as a set of `{relative_path, line}`
  pairs on the *new* side of the diff (the lines that now exist to be mutated).

  The diff runs from the merge base of `ref` and `HEAD` to the working tree, so
  it holds the branch's committed and uncommitted changes and nothing `ref` gained
  after the branch forked — what a pull request's diff shows. Untracked files
  that `.gitignore` does not exclude are new relative to any ref, so every line
  of each untracked `.ex` file is included, as `git diff` reports a newly added
  file. Only `.ex` files, because only those are discovered for mutation; reading
  other untracked files would cost time and add nothing.

  Uses `git diff -U0 --relative`, run with `root` as the working dir, so paths
  are scoped to and relative to `root`. The diff command disables
  presentation/user hooks (including text conversion) and pins prefixes because
  the output is parsed, and turns off `core.quotePath` so a non-ASCII pathname is
  returned verbatim rather than octal-escaped. `-U0` drops context lines so only
  genuinely-added lines land in the set; inter-hunk context is disabled even when
  configured by the user. Pure deletions contribute nothing (their file drops out
  entirely if it has no other changes). Returns `{:error, detail}` if git fails
  (no repo, bad ref, git missing) or finds no merge base (unrelated histories,
  or a shallow clone missing the fork point).
  """
  @spec since(Path.t(), String.t()) :: {:ok, MapSet.t()} | {:error, String.t()}
  def since(root, ref) do
    with {:ok, base} <- merge_base(root, ref),
         {:ok, diff} <- git(root, diff_args(base)),
         {:ok, untracked} <- git(root, untracked_args()) do
      {:ok, diff |> parse_diff() |> add_untracked(root, untracked)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  # `git merge-base` exits 1, printing nothing, when the two commits share no
  # history — unrelated roots, or a shallow clone cut off above the fork point.
  # A bare "failed" would leave a CI user guessing, so name the likely cause.
  defp merge_base(root, ref) do
    case System.cmd("git", ["-C", root, "merge-base", ref, "HEAD"], stderr_to_stdout: true) do
      {output, 0} ->
        {:ok, String.trim(output)}

      {"", 1} ->
        {:error,
         "no merge base between #{ref} and HEAD. In a shallow clone, fetch the history " <>
           "back to where the branch forked (for actions/checkout, `fetch-depth: 0`)."}

      {output, _status} ->
        {:error, String.trim(output)}
    end
  end

  defp diff_args(base) do
    [
      "-c",
      "core.quotePath=false",
      "diff",
      "--no-ext-diff",
      "--no-textconv",
      "--no-color",
      "--src-prefix=a/",
      "--dst-prefix=b/",
      "-U0",
      "--inter-hunk-context=0",
      "--relative",
      base
    ]
  end

  # NUL-terminated (`-z`), so a path is never quoted. Run in `root`, `ls-files`
  # lists only that subtree, relative to it — the same paths `--relative` gives
  # the diff. `*.ex` matches at any depth.
  defp untracked_args, do: ["ls-files", "--others", "--exclude-standard", "-z", "--", "*.ex"]

  defp git(root, args) do
    case System.cmd("git", ["-C", root | args], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, String.trim(output)}
    end
  end

  # Every line of each untracked file, numbered as `git diff` numbers a newly
  # added one: a final line without a trailing newline still counts.
  defp add_untracked(acc, root, output) do
    output
    |> String.split(<<0>>, trim: true)
    |> Enum.reduce(acc, fn file, acc ->
      add_lines(acc, file, 1, line_count(File.read!(Path.join(root, file))))
    end)
  end

  defp line_count(""), do: 0

  defp line_count(content) do
    newlines = content |> :binary.matches("\n") |> length()
    if String.ends_with?(content, "\n"), do: newlines, else: newlines + 1
  end

  # Fold the unified diff into a set of {file, new_line} pairs.
  #
  # The state carries the current new-side file plus how many body lines of the
  # in-progress hunk are still to be consumed (`add` remaining `+` lines, `rem`
  # remaining `-` lines). While a hunk body is being consumed we never interpret
  # a line as a header — that is what makes the parse robust against content that
  # happens to look like a `+++ ` file header or an `@@` hunk marker.
  defp parse_diff(output) do
    output
    |> String.split("\n")
    |> Enum.reduce({nil, 0, 0, MapSet.new()}, &parse_line/2)
    |> elem(3)
  end

  # Inside a hunk body: consume one line, decrementing the matching counter, and
  # never treat it as a header. `-U0` still emits `\ No newline at end of file`
  # markers, which belong to no side and must not decrement either counter.
  defp parse_line("\\" <> _, {file, add, rem, acc}) when add + rem > 0,
    do: {file, add, rem, acc}

  defp parse_line("+" <> _, {file, add, rem, acc}) when add > 0,
    do: {file, add - 1, rem, acc}

  defp parse_line("-" <> _, {file, add, rem, acc}) when rem > 0,
    do: {file, add, rem - 1, acc}

  # Header region (no hunk body pending). New-side file name, then hunk headers.
  defp parse_line("+++ " <> path, {_file, 0, 0, acc}) do
    # Git terminates an unquoted name containing a space with a tab. A tab in
    # the name itself is C-quoted, so strip the delimiter before decoding.
    case path |> String.trim_trailing("\t") |> unquote_path() do
      "/dev/null" -> {nil, 0, 0, acc}
      "b/" <> file -> {file, 0, 0, acc}
      file -> {file, 0, 0, acc}
    end
  end

  defp parse_line("@@" <> _ = line, {file, 0, 0, acc} = state) do
    case Regex.named_captures(@hunk, line) do
      %{"oc" => oc, "ns" => ns, "nc" => nc} when is_binary(file) ->
        new_start = String.to_integer(ns)
        new_count = count(nc)
        {file, new_count, count(oc), add_lines(acc, file, new_start, new_count)}

      _ ->
        state
    end
  end

  defp parse_line(_line, state), do: state

  defp add_lines(acc, _file, _start, 0), do: acc

  defp add_lines(acc, file, start, count) do
    Enum.reduce(start..(start + count - 1), acc, &MapSet.put(&2, {file, &1}))
  end

  defp count(""), do: 1
  defp count(n), do: String.to_integer(n)

  # Git C-quotes a pathname it won't print raw: the whole name (prefix included)
  # is wrapped in double quotes, with `\`-escapes for the specials and `\nnn`
  # *octal byte* escapes for the rest. `core.quotePath=false` above spares the
  # common case (a UTF-8 name), but a name containing `"`, `\`, or a control
  # character is quoted regardless — so unquote before stripping the `b/` prefix,
  # which git puts *inside* the quotes. Decoding is byte-wise: the octal escapes
  # of a UTF-8 name reassemble into exactly that name's bytes, so the result
  # matches the discovered file it names.
  defp unquote_path(<<?", rest::binary>> = path) do
    size = byte_size(rest)

    if size > 0 and :binary.last(rest) == ?" do
      unescape(binary_part(rest, 0, size - 1), "")
    else
      path
    end
  end

  defp unquote_path(path), do: path

  defp unescape(<<>>, acc), do: acc

  defp unescape(<<?\\, a, b, c, rest::binary>>, acc)
       when a in ?0..?3 and b in ?0..?7 and c in ?0..?7 do
    unescape(rest, <<acc::binary, (a - ?0) * 64 + (b - ?0) * 8 + (c - ?0)>>)
  end

  defp unescape(<<?\\, escape, rest::binary>>, acc),
    do: unescape(rest, <<acc::binary, escaped(escape)>>)

  defp unescape(<<char, rest::binary>>, acc), do: unescape(rest, <<acc::binary, char>>)

  # The named escapes; anything else (`\"`, `\\`) stands for the byte itself.
  defp escaped(?a), do: 0x07
  defp escaped(?b), do: 0x08
  defp escaped(?f), do: 0x0C
  defp escaped(?n), do: ?\n
  defp escaped(?r), do: ?\r
  defp escaped(?t), do: ?\t
  defp escaped(?v), do: 0x0B
  defp escaped(char), do: char
end
