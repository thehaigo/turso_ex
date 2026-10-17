defmodule TursoEx.DatabasePath do
  @moduledoc false

  @max_symlink_depth 40

  def normalize(path) when is_binary(path) do
    absolute_path =
      if Path.type(path) == :absolute do
        path
      else
        Path.join(File.cwd!(), path)
      end

    normalize_components("/", path_components(absolute_path), @max_symlink_depth)
  end

  defp normalize_components(path, [], _depth), do: path

  defp normalize_components(path, ["." | rest], depth),
    do: normalize_components(path, rest, depth)

  defp normalize_components(path, [".." | rest], depth),
    do: normalize_components(Path.dirname(path), rest, depth)

  defp normalize_components(path, [component | rest], depth) do
    candidate = Path.join(path, component)

    case :file.read_link(String.to_charlist(candidate)) do
      {:ok, target} when depth > 0 ->
        target = List.to_string(target)
        target = if Path.type(target) == :absolute, do: target, else: Path.join(path, target)
        target = normalize_components("/", path_components(target), depth - 1)
        normalize_components(target, rest, depth - 1)

      {:ok, _target} ->
        append_remaining(path, [component | rest])

      {:error, :einval} ->
        normalize_components(candidate, rest, depth)

      {:error, reason} when reason in [:enoent, :enotdir] ->
        append_remaining(path, [component | rest])

      {:error, _reason} ->
        append_remaining(path, [component | rest])
    end
  end

  defp append_remaining(path, components) do
    Enum.reduce(components, path, &Path.join(&2, &1))
  end

  defp path_components(path), do: String.split(path, "/", trim: true)
end
