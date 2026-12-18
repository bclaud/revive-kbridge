defmodule ReviveKbridge.Jobs do
  @moduledoc """
  Persistence context for print job history across all printers.
  """

  import Ecto.Query
  alias ReviveKbridge.Repo
  alias ReviveKbridge.Jobs.PrintJob

  def list_jobs(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    printer_id = Keyword.get(opts, :printer_id)

    base =
      from j in PrintJob,
        preload: [:printer, :gcode_file],
        order_by: [desc: j.started_at, desc: j.id],
        limit: ^limit

    query =
      if printer_id do
        from j in base, where: j.printer_id == ^printer_id
      else
        base
      end

    Repo.all(query)
  end

  def latest_jobs_by_file do
    from(j in PrintJob,
      where: not is_nil(j.gcode_file_id),
      order_by: [desc: j.started_at, desc: j.id]
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn job, acc ->
      Map.put_new(acc, job.gcode_file_id, job)
    end)
  end

  def get_job(id), do: Repo.get(PrintJob, id)

  def start_job(printer_id, filename, attrs \\ %{}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    %PrintJob{}
    |> PrintJob.changeset(
      Map.merge(
        %{
          printer_id: printer_id,
          filename: filename,
          status: "printing",
          started_at: now
        },
        attrs
      )
    )
    |> Repo.insert()
  end

  def finish_job(nil, _status), do: {:ok, nil}

  def finish_job(job_id, status) do
    case Repo.get(PrintJob, job_id) do
      nil ->
        {:error, :not_found}

      job ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        duration =
          if job.started_at do
            max(0, DateTime.diff(now, job.started_at, :second))
          else
            0
          end

        job
        |> PrintJob.changeset(%{status: status, ended_at: now, duration_sec: duration})
        |> Repo.update()
    end
  end
end
