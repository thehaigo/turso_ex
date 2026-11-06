defmodule TursoEx.RootCertificates do
  @moduledoc false

  @bundle_sha256 "a41b5d356aea97a529fe27e0f7316d2f9d946d75927476cf9cf1b90637d00505"
  @mobile_target Mix.target() in [:ios, :android]

  def prepare_for_sync do
    case System.get_env("SSL_CERT_FILE") do
      nil ->
        if @mobile_target, do: bundled_roots(), else: {:ok, nil}

      "" ->
        certificate_error("SSL_CERT_FILE is empty; set it to a readable PEM CA bundle")

      path ->
        read_certificate_file(path, false)
    end
  end

  defp bundled_roots do
    case :code.priv_dir(:turso_ex) do
      priv_dir when is_list(priv_dir) ->
        path = Path.join([List.to_string(priv_dir), "native", "cacert.pem"])
        read_certificate_file(path, true)

      _ ->
        certificate_error(
          "TursoEx cannot locate its packaged CA roots; reinstall the package with priv/native/cacert.pem"
        )
    end
  end

  defp read_certificate_file(path, bundled?) do
    case File.read(path) do
      {:ok, pem} ->
        cond do
          bundled? and sha256(pem) != @bundle_sha256 ->
            certificate_error(
              "the packaged TursoEx CA bundle failed its SHA-256 check; reinstall the package"
            )

          not contains_x509_certificate?(pem) ->
            certificate_error(
              "SSL_CERT_FILE must contain at least one readable PEM-encoded X.509 certificate"
            )

          true ->
            {:ok, pem}
        end

      {:error, _reason} when bundled? ->
        certificate_error(
          "the packaged TursoEx CA bundle is missing or unreadable; reinstall the package"
        )

      {:error, _reason} ->
        certificate_error(
          "SSL_CERT_FILE points to a missing or unreadable file; set it to a PEM CA bundle or unset it"
        )
    end
  end

  defp contains_x509_certificate?(pem) do
    pem
    |> :public_key.pem_decode()
    |> Enum.any?(fn
      {:Certificate, der, _encryption} ->
        try do
          _ = :public_key.pkix_decode_cert(der, :otp)
          true
        rescue
          _ -> false
        end

      _other ->
        false
    end)
  rescue
    _ -> false
  end

  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp certificate_error(message), do: {:error, {:error, message}}
end
