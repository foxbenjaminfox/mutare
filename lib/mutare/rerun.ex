defmodule Mutare.Rerun do
  @moduledoc false

  # A kept sandbox remembers work done in it. Only --rerun reads that
  # history for selection. No test, coverage, score or gate reads it.
  # The scan hands each file's prior observations to its own count worker.
  # Only the correspondence that worker establishes survives in the snapshot.
  alias Mutare.{CLI, Options, Result, Run, RuntimeId, Sandbox}
  alias Mutare.Rerun.Fragments
  alias Mutare.Sandbox.Mirror

  defmodule StaleError do
    @moduledoc false
    defexception message:
                   "progress changed while scanning for --rerun. Run the command again to refresh the selection."
  end

  @path "_build/.mutare_progress.json"
  # Bump between incompatible releases even when the encoding stays the same.
  @version 1
  # File.rename!/2 raises its own exception when publishing a replacement.
  @save_errors [File.Error, File.RenameError]
  @typep observations :: Fragments.observations()
  @typep history :: %{optional(Path.t()) => observations()}
  @typep stored_history :: %{generation: String.t(), files: history()}
  @type t :: %__MODULE__{generation: String.t(), previous: :record | history()}
  @enforce_keys [:generation, :previous]
  defstruct @enforce_keys

  @spec open(Path.t(), Options.t(), boolean()) :: t() | nil
  def open(root, options, rerun?) do
    if options.keep_sandbox do
      generation = generation(root, options)

      previous =
        if rerun?,
          do: matching(read(Sandbox.owned_kept_path(root, options)), generation),
          else: :record

      %__MODULE__{generation: generation, previous: previous}
    end
  end

  # A different run may have retired a kill between the scan and lock
  # acquisition. Re-reading at save time cannot restore an omitted mutant.
  # Compare the evidence selection actually saw, including survivors used
  # by the summary. Ordinary runs never select from progress.
  @spec ensure_current!(t() | nil, Path.t() | nil) :: :ok
  def ensure_current!(nil, _sandbox), do: :ok
  def ensure_current!(%{previous: :record}, _sandbox), do: :ok

  def ensure_current!(progress, sandbox) do
    if matching(read(sandbox), progress.generation) != progress.previous, do: raise(StaleError)
    :ok
  end

  # Selection and execution options can vary between iterations, and so can
  # the mutators: a key names the edit and the node delivered for it, so the
  # same key is the same mutant whoever produced it. What the key cannot show
  # is how the transform read the code around the edit. Give that
  # configuration one generation for the whole record. We don't try to prove
  # which edits a changed route or extension might affect.
  defp generation(root, options) do
    extensions = Enum.map(options.extensions, &{&1.module, &1.module.module_info(:md5)})

    Fragments.digest({
      @version,
      Path.expand(root),
      System.version(),
      Application.spec(:mutare, :vsn),
      extensions,
      options.extensions,
      options.call_routes,
      options.argument_marks,
      options.skip_lifting,
      options.expand_uses
    })
  end

  @spec for_file(t() | nil, Path.t()) :: nil | :record | observations()
  def for_file(nil, _file), do: nil
  def for_file(%{previous: :record}, _file), do: :record
  def for_file(%{previous: files}, file), do: Map.get(files, file, %{})

  # Only selection and the starting point for a merge see an incompatible
  # history as empty. A save compares the entire record, generation included.
  defp matching(%{generation: generation, files: files}, generation), do: files
  defp matching(_, _), do: %{}

  @spec read(Path.t() | nil) :: stored_history() | nil
  defp read(nil), do: nil

  defp read(sandbox) do
    with {:ok, bytes} <- Mirror.read_contained(sandbox, @path),
         {:ok, %{"generation" => generation, "files" => entries}} when is_binary(generation) <-
           JSON.decode(bytes),
         files when is_map(files) <- decode(entries, &decode_entries/1) do
      %{generation: generation, files: files}
    else
      _ -> nil
    end
  end

  # A malformed record gives us no evidence. Only these two observations
  # can cross the JSON boundary, even when a file has been edited by hand.
  defp decode(map, parse) when is_map(map) do
    Enum.reduce_while(map, %{}, fn {key, value}, acc ->
      case parse.(value) do
        nil -> {:halt, nil}
        parsed -> {:cont, Map.put(acc, key, parsed)}
      end
    end)
  end

  defp decode(_, _), do: nil

  defp decode_entries(entries) do
    decode(entries, fn
      "killed" -> :killed
      "survived" -> :survived
      _ -> nil
    end)
  end

  # The caller holds the sandbox lock. Re-read before merging, since a
  # different run may have finished between our scan and lock acquisition.
  # Preserve unscanned files and unreached candidates. Forget a key as soon
  # as its fragment goes away, becomes ambiguous or is ignored or poisoned.
  @spec record(t() | nil, Run.t()) :: :ok
  def record(nil, _), do: :ok

  def record(progress, run) do
    observations =
      Map.new(run.results, fn result ->
        {RuntimeId.of(result.site), observed(result, run.uncertain_kills)}
      end)

    save(progress, run.sandbox, run.schema, observations)
  end

  defp save(progress, sandbox, schema, observations) do
    stored = read(sandbox)
    files = matching(stored, progress.generation)

    updated =
      Enum.reduce(index(schema), files, fn {file, %{keys: keys}}, acc ->
        entries = reconcile(file, keys, Map.get(acc, file, %{}), observations)
        if map_size(entries) == 0, do: Map.delete(acc, file), else: Map.put(acc, file, entries)
      end)

    persist(sandbox, stored, %{generation: progress.generation, files: updated})
  rescue
    error in @save_errors -> warn_save_failed(error)
  end

  defp warn_save_failed(error) do
    IO.puts(:stderr, "could not save progress for --rerun: #{Exception.message(error)}")
  end

  defp persist(_sandbox, same, same), do: :ok
  defp persist(_sandbox, nil, %{files: files}) when map_size(files) == 0, do: :ok

  defp persist(sandbox, _stored, updated),
    do: Mirror.put_file_if_changed(sandbox, @path, JSON.encode!(updated))

  defp index(schema) do
    for %{rel: file, outcome: {:ok, %{progress: data}}, rendered: rendered} <-
          schema.snapshot.files,
        into: %{} do
      # Only a unique, currently active edit may inherit or record a kill.
      # This also applies when the stream never produced a result for it.
      keys = if rendered, do: Map.drop(data.keys, rendered.inactive_ids), else: data.keys
      {file, %{data | keys: keys}}
    end
  end

  # Start from the current edits. Only an unreached edit can keep its
  # previous observation. An inconclusive attempt explicitly retires it.
  defp reconcile(file, keys, previous, observations) do
    for {id, key} <- keys,
        status = Map.get(observations, {file, id}, previous[key]),
        status in [:killed, :survived],
        into: %{},
        do: {key, status}
  end

  defp observed(result, uncertain) do
    cond do
      result.status == :survived -> :survived
      Result.kill?(result.status) and not MapSet.member?(uncertain, result.site.id) -> :killed
      true -> :retire
    end
  end

  # Empty --since and --rerun scans still see edits and ignores. The runner
  # never claims a sandbox here. Lock an existing record before publishing
  # reports, but leave the save to the same completion decision as a full run.
  @spec with_empty_record(t() | nil, Path.t(), Options.t(), Mutare.Schema.t(), ((-> :ok) -> :ok)) ::
          :ok | {:error, String.t()}
  def with_empty_record(progress, root, options, schema, publish) do
    case empty_lock(progress, root, options) do
      :none ->
        # A vanished record also invalidates a selection that relied on it.
        ensure_current!(progress, nil)
        publish.(fn -> :ok end)

      {:ok, sandbox, lock} ->
        try do
          ensure_current!(progress, sandbox)
          publish.(fn -> save(progress, sandbox, schema, %{}) end)
        after
          Sandbox.release_lock(lock)
        end

      {:error, _} = refusal ->
        refusal
    end
  end

  defp empty_lock(nil, _, _), do: :none

  defp empty_lock(_progress, root, options) do
    sandbox = Sandbox.owned_kept_path(root, options)

    if sandbox && Mirror.contains_regular_file?(sandbox, @path),
      do: {:ok, sandbox, Sandbox.acquire_lock(root, options)},
      else: :none
  rescue
    error in ArgumentError ->
      {:error, Exception.message(error)}

    # Even the lock file is only for saving progress on an empty scan.
    error in @save_errors ->
      warn_save_failed(error)
      :none
  end

  # How many earlier kills this selection left out. Only a rerun leaves any
  # out, so a schema built another way answers 0. A result set short of them
  # is not the selection's: the CLI holds the CI gates back from it.
  @spec carried(Mutare.Schema.t()) :: non_neg_integer()
  def carried(%Mutare.Schema{snapshot: nil}), do: 0

  def carried(%Mutare.Schema{snapshot: %{files: files}}) do
    for %{outcome: {:ok, %{progress: %{carried: carried}}}} <- files, reduce: 0 do
      total -> total + carried
    end
  end

  @spec summary(t(), Run.t() | Mutare.Schema.t()) :: String.t()
  def summary(%{previous: files}, _) when files == %{},
    do: "No matching progress for --rerun. Starting with the current selection."

  def summary(%{previous: files}, %Run{} = run),
    do: summary(files, run.schema, run.results, run.uncertain_kills)

  def summary(%{previous: files}, %Mutare.Schema{} = schema),
    do: summary(files, schema, [], MapSet.new())

  defp summary(files, schema, results, uncertain) do
    index = index(schema)
    skipped = carried(schema)

    rechecked =
      for %{site: site} = result <- results,
          key = index[site.file].keys[RuntimeId.local(site)],
          get_in(files, [site.file, key]) == :survived,
          status = observed(result, uncertain),
          status != :retire,
          do: status

    killed = Enum.count(rechecked, &(&1 == :killed))
    count = length(rechecked)

    notice = "Skipped #{skipped} previously killed mutant#{CLI.plural(skipped)}."

    if count == 0,
      do: notice,
      else:
        "#{notice} Rechecked #{count} previous survivor#{CLI.plural(count)}, #{killed} now killed."
  end
end
