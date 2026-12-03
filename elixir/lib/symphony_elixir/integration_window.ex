defmodule SymphonyElixir.IntegrationWindow do
  @moduledoc """
  Pure timing and cost policy over the already dependency-ordered ready queue.

  The caller supplies monotonic queue ages, current runner availability, and
  trusted component classifications. Existing ordering is preserved, including
  when a prerequisite must run before urgent work. A window never mutates
  queue state and speculative work never grants release evidence.
  """

  @type change :: %{id: String.t(), queued_at_ms: integer(), urgent: boolean(), components: [String.t()]}
  @type component_cost :: %{validation: non_neg_integer(), conflict: non_neg_integer()}
  @type policy :: %{
          max_batch: pos_integer(),
          max_wait_ms: non_neg_integer(),
          budget: non_neg_integer(),
          default_cost: component_cost(),
          component_costs: %{optional(String.t()) => component_cost()}
        }
  @type availability :: %{now_ms: integer(), available_slots: non_neg_integer()}
  @type window ::
          {:start,
           %{
             selected: [String.t()],
             validation_cost: non_neg_integer(),
             conflict_cost: non_neg_integer(),
             reason: :urgent | :max_wait | :full | :cost_boundary
           }}
          | {:wait, :empty | :no_slots | {:until_ms, integer()}}
          | {:error, :invalid_window}

  @type snapshot :: %{head: String.t(), tree: String.t()}
  @type predecessor :: %{base: snapshot(), candidate: snapshot()}
  @type speculation :: %{actual_base: snapshot(), target: snapshot(), release_evidence: false}

  @doc false
  @spec valid_policy?(term()) :: boolean()
  def valid_policy?(%{
        max_batch: size,
        max_wait_ms: wait,
        budget: budget,
        default_cost: default,
        component_costs: costs
      }) do
    is_integer(size) and size > 0 and nonnegative?(wait) and nonnegative?(budget) and
      cost?(default) and is_map(costs) and not is_struct(costs) and
      Enum.all?(costs, fn {label, cost} -> label?(label) and cost?(cost) end)
  end

  def valid_policy?(_), do: false

  @spec decide([change()], policy(), availability()) :: window()
  def decide(changes, policy, %{now_ms: now, available_slots: slots})
      when is_list(changes) and is_integer(now) and is_integer(slots) and slots >= 0 do
    if valid_policy?(policy) and valid_changes?(changes, now) do
      decide_verified(changes, policy, now, slots)
    else
      {:error, :invalid_window}
    end
  end

  def decide(_, _, _), do: {:error, :invalid_window}

  @doc "Plan against the exact in-flight predecessor only when the dependent expects that exact snapshot."
  @spec speculate(boolean(), snapshot(), predecessor(), snapshot()) ::
          {:ok, speculation()} | {:wait, :disabled | :unproven_predecessor}
  def speculate(true, actual, %{base: base, candidate: candidate}, expected) do
    if exact?(actual, base) and exact?(candidate, expected) and candidate.head != base.head do
      {:ok, %{actual_base: Map.take(actual, [:head, :tree]), target: Map.take(candidate, [:head, :tree]), release_evidence: false}}
    else
      {:wait, :unproven_predecessor}
    end
  end

  def speculate(false, _, _, _), do: {:wait, :disabled}
  def speculate(_, _, _, _), do: {:wait, :unproven_predecessor}

  @doc "A landed predecessor still requires normal admission and exact validation against the fresh base."
  @spec reconcile(speculation(), snapshot()) :: :waiting | :replan | :invalidate
  def reconcile(%{actual_base: old, target: target, release_evidence: false}, current) do
    cond do
      exact?(target, current) -> :replan
      exact?(old, current) -> :waiting
      true -> :invalidate
    end
  end

  def reconcile(_, _), do: :invalidate

  defp decide_verified([], _, _, _), do: {:wait, :empty}

  defp decide_verified(changes, policy, now, 0) do
    deadline = deadline(changes, policy)
    if now < deadline, do: {:wait, {:until_ms, deadline}}, else: {:wait, :no_slots}
  end

  defp decide_verified(changes, policy, now, _slots) do
    through_urgent = Enum.find_index(changes, & &1.urgent)
    # An urgent item can accelerate its prerequisite prefix but never jumps over it.
    consider = if through_urgent == nil, do: changes, else: Enum.take(changes, through_urgent + 1)
    bounded = Enum.take(consider, policy.max_batch)
    initial = {[], %{}, 0, 0}

    {selected, _counts, validation, conflict} =
      Enum.reduce_while(bounded, initial, fn change, {prior, counts, validation, conflict} = acc ->
        {counts, next_validation, next_conflict} = charge(change.components, counts, validation, conflict, policy)

        if prior == [] or next_validation + next_conflict <= policy.budget,
          do: {:cont, {[change.id | prior], counts, next_validation, next_conflict}},
          else: {:halt, acc}
      end)

    deadline = deadline(changes, policy)
    count = length(selected)

    case reason(through_urgent, deadline, now, count, length(bounded), policy.max_batch) do
      {:wait, _} = waiting ->
        waiting

      reason ->
        {:start,
         %{
           selected: Enum.reverse(selected),
           validation_cost: validation,
           conflict_cost: conflict,
           reason: reason
         }}
    end
  end

  defp deadline(changes, policy), do: Enum.min_by(changes, & &1.queued_at_ms).queued_at_ms + policy.max_wait_ms

  defp reason(urgent, deadline, now, count, bounded, cap) do
    cond do
      urgent != nil -> :urgent
      now >= deadline -> :max_wait
      count == cap -> :full
      count < bounded -> :cost_boundary
      true -> {:wait, {:until_ms, deadline}}
    end
  end

  defp charge(components, counts, validation, conflict, policy) do
    Enum.reduce(components, {counts, validation, conflict}, fn component, {counts, validation, conflict} ->
      cost = Map.get(policy.component_costs, component, policy.default_cost)

      case Map.get(counts, component, 0) do
        0 -> {Map.put(counts, component, 1), validation + cost.validation, conflict}
        shared -> {Map.put(counts, component, shared + 1), validation, conflict + shared * cost.conflict}
      end
    end)
  end

  defp valid_changes?(changes, now) do
    Enum.all?(changes, &change?(&1, now)) and Enum.uniq_by(changes, & &1.id) == changes
  end

  defp change?(%{id: id, queued_at_ms: at, urgent: urgent, components: cs}, now) do
    label?(id) and is_boolean(urgent) and is_integer(at) and at <= now and
      is_list(cs) and cs != [] and Enum.all?(cs, &label?/1) and Enum.uniq(cs) == cs
  end

  defp change?(_, _), do: false

  defp cost?(%{validation: validation, conflict: conflict}), do: nonnegative?(validation) and nonnegative?(conflict)
  defp cost?(_), do: false
  defp nonnegative?(n), do: is_integer(n) and n >= 0
  defp label?(value), do: is_binary(value) and byte_size(value) in 1..256

  defp exact?(%{head: head, tree: tree}, %{head: head, tree: tree}), do: oid?(head) and oid?(tree)
  defp exact?(_, _), do: false
  defp oid?(value), do: is_binary(value) and Regex.match?(~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/, value)
end
