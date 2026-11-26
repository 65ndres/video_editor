class VideosController < ApplicationController
  def generation_status
    required_params("gen_id")

    job = Job.find_by_gen_id(params["gen_id"])

    if job
      if job.status == Job::COMPLETED
        render json: { "success": "true", "status": 204, "body": { "completed": true, "file_path": job.file_path  } }
      elsif job.status == Job::FAILED
        render json: { "success": "true", "status": 204, "body": { "completed": false, "failed": true, "error": "Generation failed" } }
      else
        render json: { "success": "true", "status": 204, "body": { "completed": false, "error": "Not ready yet" } }
      end
    else
      render json: { "success": "true", "status": 204, "body": { "completed": false, "error": "Record not found" } }
    end
  end


  private

  def required_params(*list)

    all_present = list.reduce(true) do |is_present, param|
      is_present && params[param].present?
    end

    if !all_present
      render json: { "success": "false", "status": 404, "body": { "error": "Missing params" } }
    end
  end

end
