defmodule Crawler.Parser.JsParser.Levels do
  @moduledoc false

  # What the grammar keeps for each open level: the kind of its container, the
  # class field that it reads, and whether it is the body of a class member. The
  # parameters of a function close without a change to what is deeper, so a level
  # opens again with what it had, until another level closes.

  @empty {nil, nil, false}

  def new, do: {[@empty], []}

  @doc "The heap words of the open levels and of `pushed` levels that can open again."
  def words(depth, pushed), do: 6 * (depth + 1 + pushed)

  def open({levels, []}), do: {[@empty | levels], []}
  def open({levels, [level | deeper]}), do: {[level | levels], deeper}

  def close({[_level], _deeper} = levels), do: put_elem(levels, 1, [])
  def close({[_level | levels], _deeper}), do: {levels, []}

  def close_parameters({[_level], _deeper} = levels), do: levels
  def close_parameters({[@empty | levels], []}), do: {levels, []}
  def close_parameters({[level | levels], deeper}), do: {levels, [level | deeper]}

  def container({[{kind, _field, _member?} | _levels], _deeper}), do: kind
  def field({[{_kind, field, _member?} | _levels], _deeper}), do: field

  @doc "Whether the level that a brace closes is the body of a class member."
  def member?({[_level], [{_kind, _field, member?} | _deeper]}), do: member?
  def member?({[_level], []}), do: false
  def member?({[{_kind, _field, member?} | _levels], _deeper}), do: member?

  @doc "The kind of the container around the current level."
  def outer_container({[_level, {kind, _field, _member?} | _levels], _deeper}), do: kind
  def outer_container(_levels), do: nil

  # A level can open again with a container.
  def put_container({[{:class, field, member?} | levels], deeper}, _kind),
    do: {[{:class, field, member?} | levels], deeper}

  def put_container({[{_kind, field, member?} | levels], deeper}, kind),
    do: {[{kind, field, member?} | levels], deeper}

  def put_member({[{kind, field, _member?} | levels], deeper}),
    do: {[{kind, field, true} | levels], deeper}

  def put_field({[{_kind, field, _member?} | _levels], _deeper} = levels, field), do: levels

  def put_field({[{kind, _field, member?} | levels], deeper}, field),
    do: {[{kind, field, member?} | levels], deeper}

  def end_outer_field({[level, {kind, field, member?} | levels], deeper}) when field != nil,
    do: {[level, {kind, nil, member?} | levels], deeper}

  def end_outer_field(levels), do: levels
end
