defmodule Crawler.HTTP.Execution do
  @moduledoc false

  # Live execution authority and deadline checks for every request hop.

  alias Crawler.Deadline
  alias Crawler.HTTP.Failure
  alias Crawler.HTTP.Transport

  @authority_options [
    scope: :crawler_scope,
    generation: :crawler_generation,
    queue: :crawler_queue,
    execution_lease: :crawler_execution_lease
  ]

  @doc "Binds send-time authority and the earlier deadline onto a frozen request."
  def bind(request, context, port) do
    deadline =
      earlier(
        context[:deadline] || context[:crawler_deadline],
        request.options[:crawler_deadline]
      )

    authority =
      Map.new(@authority_options, fn {key, option} ->
        {key, Map.get(context, key, request.options[option])}
      end)

    options = Enum.map(@authority_options, fn {key, option} -> {option, authority[key]} end)

    live =
      authority
      |> Map.merge(%{
        deadline: deadline,
        crawler_deadline: deadline,
        port: port,
        streams?: Transport.streams?(request)
      })
      |> Map.merge(
        Map.take(context, [
          :control_accounting,
          :credit_restart,
          :max_body,
          :body_receipt,
          :body_funded
        ])
      )

    {Req.Request.merge_options(request, [{:crawler_deadline, deadline} | options]), live}
  end

  @doc "Notes that a hop is sent, so a wait for credit is no longer at the start."
  def sent(request) do
    case context(request) do
      %{credit_restart: :start} = context ->
        context = %{context | credit_restart: :transport}
        Req.Request.put_private(request, :crawler_execution_context, context)

      _ ->
        request
    end
  end

  def context(request), do: Req.Request.get_private(request, :crawler_execution_context, %{})

  def check_deadline(request) do
    case request.options[:crawler_deadline] do
      nil -> :ok
      %Deadline{} = deadline -> Deadline.check(deadline)
    end
  end

  def check(request) do
    with :ok <- check_deadline(request) do
      generation = request.options[:crawler_generation]
      lease = request.options[:crawler_execution_lease]

      cond do
        is_nil(generation) and is_nil(lease) ->
          :ok

        context(request).port.current?(%{
          scope: request.options[:crawler_scope],
          generation: generation,
          queue: request.options[:crawler_queue],
          execution_lease: lease
        }) ->
          :ok

        true ->
          {:error, :stale}
      end
    end
  end

  def failure?(%Failure{origin: nil, reason: reason}),
    do: reason == :stale or match?({:deadline, _kind}, reason)

  def failure?(%Crawler.HTTP.DeadlineExceeded{}), do: true
  def failure?(_outcome), do: false

  defp earlier(nil, deadline), do: deadline
  defp earlier(deadline, nil), do: deadline
  defp earlier(left, right), do: if(left.at <= right.at, do: left, else: right)
end
