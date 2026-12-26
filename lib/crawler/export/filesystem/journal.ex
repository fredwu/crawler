defmodule Crawler.Export.Filesystem.Journal do
  @moduledoc false
  # What a claim did in its staging area, one frame for each step:
  #
  # - `{:path, area, path}` before the entry is created.
  # - `{:created, identity}` after it, for the path before this frame.
  # - `:refused` instead, when the entry was not created.
  # - `{:promoting, source}` before a rename can publish `source`.
  # - `{:outcome, outcome}` when the claim ends after that, before the first file
  #   goes: only then can the staged source be missing for another reason.
  #
  # A write that was cut off leaves the start of a frame at the end. The step that
  # the frame announces did not begin, so the end of a claim uses what is before it.

  alias Crawler.Export.Filesystem.Policy

  @frame_bytes 4_096

  @enforce_keys [:path, :id, :fd, :bytes, :count, :max_bytes, :max_entries]
  defstruct @enforce_keys

  @doc "Opens the journal at `path`, which moves to the claim's own path later."
  def open(receipt, path) do
    with {:ok, fd} <- :file.open(path, [:append, :binary, :raw]) do
      {:ok,
       %__MODULE__{
         path: Policy.journal_path(receipt.claim),
         id: receipt.journal_id,
         fd: fd,
         bytes: 0,
         count: length(Policy.areas()),
         max_bytes: receipt.limits.max_journal_bytes,
         max_entries: receipt.limits.max_entries
       }}
    end
  end

  def close(%__MODULE__{fd: nil} = journal), do: journal

  def close(%__MODULE__{fd: fd} = journal) do
    _ = :file.close(fd)
    %{journal | fd: nil}
  end

  @doc """
  Announces an entry. `created/2` or `refused/1` must follow, or nothing when its
  identity is unknown.
  """
  def path(journal, area, path), do: entry(journal, {:path, area, path})

  def created(journal, id), do: append(journal, {:created, id})

  @doc "Notes that the announced entry is not this claim's, because the path has another."
  def refused(journal) do
    case append(journal, :refused) do
      {:ok, journal} -> journal
      {:error, _reason} -> journal
    end
  end

  def promoting(journal, source), do: entry(journal, {:promoting, source})

  # The room that is left after an entry is enough for the frame that ends it.
  defp entry(%__MODULE__{} = journal, term) do
    with :ok <- check_room(journal),
         {:ok, journal} <- append(journal, term),
         do: {:ok, %{journal | count: journal.count + 1}}
  end

  defp check_room(%__MODULE__{fd: nil}), do: {:error, :closed}

  defp check_room(%__MODULE__{} = journal) do
    with {:ok, info} <- Policy.raw_info(journal.path),
         true <- Policy.record_identity(info) == journal.id or {:error, :ownership_changed},
         size = max(elem(info, 1), journal.bytes),
         true <- size + @frame_bytes <= journal.max_bytes or {:error, :journal_limit},
         true <- journal.count < journal.max_entries or {:error, :entry_limit} do
      :ok
    end
  end

  defp append(%__MODULE__{fd: fd} = journal, term) do
    frame = frame(term)

    with :ok <- :file.write(fd, frame),
         do: {:ok, %{journal | bytes: journal.bytes + byte_size(frame)}}
  end

  defp frame(term) do
    bytes = :erlang.term_to_binary(term)
    <<byte_size(bytes)::32, bytes::binary>>
  end

  @doc """
  Reads a journal as `{:ok, steps}`. The entries are `{area, path, identity}`, the
  latest first, and `identity` is `nil` for one whose identity was not recorded.
  """
  def read(receipt) do
    path = Policy.journal_path(receipt.claim)
    steps = %{entries: [], pending: nil, promoting: nil, outcome: nil, bytes: 0, torn?: false}
    count = receipt.limits.max_entries - length(Policy.areas())

    with :ok <- Policy.raw_matches(path, receipt.journal_id),
         {:ok, bytes} <- Policy.bounded_read(path, receipt.limits.max_journal_bytes),
         {:ok, steps} <- decode(bytes, steps, count),
         do: {:ok, settle_pending(steps)}
  end

  @doc "Records how the claim ended, in place of a frame that was cut off."
  def outcome(receipt, steps, outcome) do
    path = Policy.journal_path(receipt.claim)

    with {:ok, fd} <- :file.open(path, [:read, :write, :binary, :raw]) do
      try do
        with {:ok, info} <- :file.read_file_info(fd),
             true <-
               Policy.record_identity(info) == receipt.journal_id or
                 {:error, :ownership_changed},
             {:ok, _position} <- :file.position(fd, steps.bytes),
             :ok <- :file.truncate(fd),
             do: :file.write(fd, frame({:outcome, outcome}))
      after
        :file.close(fd)
      end
    end
  end

  defp decode(<<>>, steps, _count), do: {:ok, steps}

  defp decode(<<size::32, _::binary>>, _steps, _count) when size > @frame_bytes,
    do: {:error, :invalid_journal}

  defp decode(<<size::32, frame::binary-size(size), rest::binary>>, steps, count) do
    with {:ok, term} <- decode_frame(frame),
         {:ok, steps, used} <- step(term, steps),
         true <- used <= count or {:error, :invalid_journal},
         do: decode(rest, %{steps | bytes: steps.bytes + 4 + size}, count - used)
  end

  defp decode(_cut_off, steps, _count), do: {:ok, %{steps | torn?: true}}

  defp decode_frame(<<131, 80, _::binary>>), do: {:error, :invalid_journal}

  defp decode_frame(frame) do
    {:ok, :erlang.binary_to_term(frame, [:safe])}
  rescue
    ArgumentError -> {:error, :invalid_journal}
  end

  defp step({:path, area, path}, steps) do
    if area in Policy.areas() and Policy.relative(path) == :ok,
      do: {:ok, %{settle_pending(steps) | pending: {area, path}}, 1},
      else: {:error, :invalid_journal}
  end

  defp step({:created, id}, %{pending: {area, path}} = steps) do
    if Policy.identity?(id, :regular) or Policy.identity?(id, :directory),
      do: {:ok, %{steps | entries: [{area, path, id} | steps.entries], pending: nil}, 0},
      else: {:error, :invalid_journal}
  end

  defp step(:refused, %{pending: {_area, _path}} = steps), do: {:ok, %{steps | pending: nil}, 0}

  defp step({:promoting, source}, %{promoting: nil} = steps) do
    if source == :archive or Policy.relative(source) == :ok,
      do: {:ok, %{settle_pending(steps) | promoting: source}, 1},
      else: {:error, :invalid_journal}
  end

  defp step({:outcome, outcome}, %{promoting: source, outcome: nil} = steps)
       when not is_nil(source) and outcome in [:promoted, :aborted],
       do: {:ok, %{steps | outcome: outcome}, 0}

  defp step(_term, _steps), do: {:error, :invalid_journal}

  defp settle_pending(%{pending: nil} = steps), do: steps

  defp settle_pending(%{pending: {area, path}} = steps),
    do: %{steps | entries: [{area, path, nil} | steps.entries], pending: nil}
end
