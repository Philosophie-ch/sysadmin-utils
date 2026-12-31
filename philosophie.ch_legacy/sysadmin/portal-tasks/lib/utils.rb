require 'csv'

SUPPORTED_ASSET_TYPES = ["audio_block", "video_block", "picture_block", "pdf_block", "text_and_picture"]

# Take them from the language.rb in the portal code
SUPPORTED_LANGUAGE_CODES = ["en-UK", "it", "fr", "de", "en"]


# Live progress on the terminal for scripts that loop over rows.
# Writes to stdout directly: in the portal prod env Rails.logger goes to the log file.
# Prints a line as soon as the script is loaded (this file is required at the top of every script),
# then about every sqrt(total) rows (so the number of lines grows slowly with the CSV size),
# plus the first and the last row. Error rows are printed as they happen, up to MAX_PRINTED_ERRORS.
# Elapsed time counts from the script start (setup included); time left uses the loop's speed only.
class Progress
  MAX_PRINTED_ERRORS = 10
  MAX_ERROR_LENGTH = 150
  MIN_DONE_FOR_ETA = 0.02
  SCRIPT_STARTED_AT = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  $stdout.sync = true
  puts "[#{File.basename($PROGRAM_NAME)}] started, setting up..."

  def initialize(name, total)
    @name = name
    @total = total
    @done = 0
    @counts = Hash.new(0)
    @printed_errors = 0
    @loop_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    @step = Progress.step_for(total)
    say("setup took #{format_duration(@loop_started_at - SCRIPT_STARTED_AT)}; starting #{total} rows, progress every #{@step}")
  end

  def self.step_for(total)
    step = Math.sqrt(total).round
    step = (step / 5.0).round * 5 if step > 20
    [step, 1].max
  end

  # status: the row's status ('success', 'partial success', 'error', 'unhandled error', ...).
  # Without a status (row not finished yet when ticking), only rows done and time are shown.
  def tick(status = nil, error_message = nil)
    @done += 1
    unless status.nil?
      status = status.to_s
      kind = status.include?('error') ? 'error' : (status.include?('partial') ? 'partial' : 'ok')
      @counts[kind] += 1
      print_error(status, error_message) if kind == 'error'
    end
    say(progress_line) if @done == 1 || @done == @total || (@done % @step).zero?
  end

  def finish
    say(["finished #{@done}/#{@total} rows", counts_text, "took #{format_duration(elapsed)}"].compact.join(' | '))
  end

  private

  def print_error(status, error_message)
    @printed_errors += 1
    if @printed_errors <= MAX_PRINTED_ERRORS
      message = error_message.to_s.gsub(/\s+/, ' ').strip
      message = "#{message[0, MAX_ERROR_LENGTH]}..." if message.length > MAX_ERROR_LENGTH
      say("row #{@done}: #{status}: #{message}")
    elsif @printed_errors == MAX_PRINTED_ERRORS + 1
      say("more errors not printed, see the report")
    end
  end

  def progress_line
    percent = @total.zero? ? 100 : (@done * 100 / @total)
    line = ["#{@done}/#{@total} (#{percent}%)", counts_text, "#{format_duration(elapsed)} elapsed"].compact.join(' | ')
    remaining = @total - @done
    if remaining > 0 && @done >= @total * MIN_DONE_FOR_ETA
      line += ", ~#{format_duration(loop_elapsed / @done * remaining)} left"
    end
    line
  end

  def counts_text
    return nil if @counts.empty?
    parts = ["ok #{@counts['ok']}"]
    parts << "partial #{@counts['partial']}" if @counts['partial'] > 0
    parts << "error #{@counts['error']}"
    parts.join(', ')
  end

  # since the script started (setup included)
  def elapsed
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - SCRIPT_STARTED_AT
  end

  # since the loop started (for the time-left estimate)
  def loop_elapsed
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - @loop_started_at
  end

  def format_duration(seconds)
    seconds = seconds.round
    hours, rest = seconds.divmod(3600)
    minutes, secs = rest.divmod(60)
    return "#{hours}h#{minutes}m" if hours > 0
    return "#{minutes}m#{secs}s" if minutes > 0
    "#{secs}s"
  end

  def say(text)
    puts "[#{@name}] #{text}"
  end
end


# Pre-check for every script: stops the whole run before any row is touched when a non-blank id
# appears on more than one row (e.g. a copied row with its id left in would overwrite the same
# record again and again). ids: the id values in row order; blank ones (e.g. POST rows) are ignored.
def abort_on_duplicate_ids!(ids)
  rows_by_id = Hash.new { |hash, key| hash[key] = [] }
  ids.each_with_index do |id, index|
    value = id.to_s.strip
    rows_by_id[value] << index + 1 unless value.empty?
  end

  duplicates = rows_by_id.select { |_, rows| rows.size > 1 }
  return if duplicates.empty?

  puts "ABORTED: these ids appear on more than one row. Nothing was changed. Fix the CSV and run again."
  duplicates.each { |id, rows| puts "  id #{id}: data rows #{rows.join(', ')} (header not counted)" }
  exit 1
end


def generate_csv_report(report, models_affected)
  return if report.empty?
  headers = report.first.keys

  csv_string = CSV.generate do |csv|
    csv << headers
    report.each do |row|
      csv << headers.map { |header| row[header] }
    end
  end

  base_folder = 'portal-tasks-reports'
  FileUtils.mkdir_p(base_folder) unless Dir.exist?(base_folder)

  file_name = "#{base_folder}/#{Time.now.strftime('%y%m%d')}_#{models_affected}_tasks_report.csv"

  begin
    File.write(file_name, csv_string)
    puts "File written successfully to #{file_name}"
  rescue Errno::EACCES => e
    puts "Permission denied: #{e.message}"
  rescue Errno::ENOSPC => e
    puts "No space left on device: #{e.message}"
  rescue StandardError => e
    puts "An error occurred: #{e.message}"
  end

  Rails.logger.info("\n\n\n============ Report generated at #{file_name} ============\n\n\n")
end


def download_asset(base_dir, filename, asset_path, asset_type)

  report = {
    status: "not started",
    error_message: "",
    error_trace: ""
  }

  unless SUPPORTED_ASSET_TYPES.include?(asset_type)
    report[:status] = "failed"
    report[:error_message] = "Unsupported asset type: #{asset_type}"
    return report
  end

  begin
    destination_path = "#{base_dir}/#{filename}"
    FileUtils.mkdir_p(base_dir) unless Dir.exist?(base_dir)

    if File.exist?(destination_path)
      report[:status] = "skipped"
      report[:error_message] = "File #{destination_path} already exists"
      return report
    end

    open(destination_path, 'wb') do |file|
      file << open(asset_path).read
    end

    report[:status] = "success"
    return report

  rescue StandardError => e
    report[:status] = "unhandled exception"
    report[:error_message] = "#{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    return report
  end
end


def process_asset_urls(unprocessed_asset_urls)
  split = unprocessed_asset_urls.split(',').map(&:strip).filter(&:present?)

  result = split.map do |url|
    if url.start_with?('http://', 'https://')
      url
    elsif url == 'empty'
      ""
    else
      "https://assets.philosophie.ch/#{url}"
    end
  end

  return result
end


def unprocess_asset_urls(processed_urls)
  unprocessed = processed_urls.map do |url|
    url.gsub('https://assets.philosophie.ch/', '')
  end

  return unprocessed.join(', ')
end


class UrlResolutionError < StandardError; end

def fetch_with_redirect(url, limit = 20)
  raise UrlResolutionError, 'too many HTTP redirects' if limit == 0

  uri = URI(url)
  response = Net::HTTP.get_response(uri)

  case response
  when Net::HTTPSuccess then
    response
  when Net::HTTPRedirection then
    location = response['location']
    new_uri = URI(location)

    unless new_uri.host
      new_uri = uri + location
    end

    Rails.logger.warn("URL '#{url}' redirected to '#{new_uri}'. Iteration: #{limit}")
    fetch_with_redirect(new_uri, limit - 1)
  else
    response.value
  end
end


# The assets server refuses requests for a while after too many of them.
# A missing file answers 404, so it is reported at once, without waiting.
REFUSED_CODES = ['403', '429', '503'].freeze unless defined?(REFUSED_CODES)
SECONDS_BETWEEN_RETRIES = 60 unless defined?(SECONDS_BETWEEN_RETRIES)
MAX_RETRIES_PER_RUN = 20 unless defined?(MAX_RETRIES_PER_RUN)

$resolved_asset_urls = {}
$asset_retries_left = MAX_RETRIES_PER_RUN

# Like fetch_with_redirect, but waits and tries again when the server refuses.
# The retries are shared by the whole run, so that a run cannot wait forever.
def fetch_with_retries(url)
  fetch_with_redirect(url)
rescue Net::ProtocolError => e
  code = e.respond_to?(:response) ? e.response&.code.to_s : ''
  raise unless REFUSED_CODES.include?(code) && $asset_retries_left > 0

  $asset_retries_left -= 1
  Rails.logger.warn("Assets server answered #{code}. Waiting #{SECONDS_BETWEEN_RETRIES} seconds, #{$asset_retries_left} retries left.")
  sleep(SECONDS_BETWEEN_RETRIES)
  retry
end


def check_asset_urls_resolve(processed_urls, asset_type: nil)
  report = {
    status: 'not started',
    error_message: '',
    error_urls: "",
    error_trace: '',
  }

  error_urls = []

  begin

    processed_urls.each do |url|
      begin

        if url.blank?
          next
        end

        # Logos and issue PDFs repeat in many rows: check each file once per run
        if $resolved_asset_urls[[url, asset_type]]
          next
        end

        # Use AssetUrlService.generate() which:
        # - Returns signed URL for assets.philosophie.ch URLs (handles 403 auth)
        # - Passes through external URLs unchanged
        # - Returns nil for blank input
        # - Appends default extension when asset_type is provided and path has no extension
        generate_opts = {}
        generate_opts[:asset_type] = asset_type if asset_type
        url_to_check = AssetUrlService.generate(url, **generate_opts) || url

        response = fetch_with_retries(url_to_check)

        if response.is_a?(Net::HTTPSuccess)
          $resolved_asset_urls[[url, asset_type]] = true
        else
          error_urls << url  # Report original URL, not signed one
        end

      rescue => e
        error_urls << url
        report[:error_message] += " --- #{e.class} :: #{e.message}"
      end
    end

    if error_urls.blank?

      report[:status] = 'success'
      return report

    else
      report[:status] = 'url error'
      report[:error_message] = "The following URLs could not be resolved: #{error_urls.join(', ')}"
      report[:error_urls] = error_urls.join(', ')
      return report
    end

  rescue => e
    report[:status] = 'unhandled error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    return report
  end
end


def get_page_by_urlname_and_language(urlname, language_code)
  Alchemy::Page.find_by(urlname: urlname, language_code: language_code)
end
