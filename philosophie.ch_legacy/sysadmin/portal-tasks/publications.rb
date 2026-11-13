require 'csv'

require_relative 'lib/utils'
require_relative 'lib/publication_tools'

TABLE_NAME = 'publications'
ENTITY_NAME = 'publication'
KEY = :publication_key  # indexed unique key to identify an entity
KEY_NAME = KEY.to_s
MODEL = Publication
MODEL_NAME = "#{MODEL.name}"
FILE_NAME = "#{__FILE__}"


def main(csv_file, log_level = 'info')

  ############
  # SETUP
  ############

  ActiveRecord::Base.logger.level = Logger::WARN
  ActiveSupport::Deprecation.behavior = :silence  # silence useless deprecation warnings
  ActiveSupport::Deprecation.silenced = true
  ActiveSupport::Deprecation.debug = false  # Disable debug mode for deprecations


  Rails.logger.level = Logger::INFO

  case log_level.downcase
  when 'debug'
    Rails.logger.level = Logger::DEBUG
  when 'info'
    Rails.logger.level = Logger::INFO
  when 'warn'
    Rails.logger.level = Logger::WARN
  when 'error'
    Rails.logger.level = Logger::ERROR
  else
    Rails.logger.level = Logger::INFO
  end


  report = []
  processed_lines = 0

  csv_data = CSV.read(csv_file, col_sep: ',', headers: true, encoding: 'utf-16')
  total_lines = csv_data.size
  abort_on_duplicate_ids!(csv_data.map { |row| row['id'] })


  ############
  # MAIN
  ############

  progress = Progress.new(TABLE_NAME, total_lines)

  csv_data.each do |row|
    Rails.logger.info("Processing row #{processed_lines + 1} of #{total_lines}")
    # Read data
    subreport = {
      _incoming: row['_incoming'] || '',
      _sort: row['_sort'] || '',
      id: row['id'] || '',
      published: row['published'] || '',
      hidden: row['hidden'] || '',
      name: row['name'] || '',
      pre_headline: row['pre_headline'] || '',
      title: row['title'] || '',
      lead_text: row['lead_text'] || '',
      embedded_html_base_name: row['embedded_html_base_name'] || '',
      date: row['date'] || '',
      KEY => row[KEY_NAME] || '',
      url_prefix: row['url_prefix'] || '',
      open_access: row['open_access'] || '',
      pub_type: row['pub_type'] || '',
      link: row['link'] || '',
      _request: row['_request'] || '',
      bibkey: row['bibkey'] || '',
      pure_html_asset: row['pure_html_asset'] || '',
      doi: row['doi'] || '',
      spps_type: row['spps_type'] || '',
      spps_type_other: row['spps_type_other'] || '',
      work_type: row['work_type'] || '',
      work_type_other: row['work_type_other'] || '',
      institution: row['institution'] || '',
      institution_other: row['institution_other'] || '',
      supervisors: row['supervisors'] || '',
      supervisors_others: row['supervisors_others'] || '',
      ects: row['ects'] || '',
      mark: row['mark'] || '',
      mark_max: row['mark_max'] || '',
      distinction: row['distinction'] || '',
      embedded_content_asset_url: row['embedded_content_asset_url'] || '',
      created_at: row['created_at'] || '',

      _kw_level1: row['_kw_level1'] || '',
      _kw_level2: row['_kw_level2'] || '',
      _kw_level3: row['_kw_level3'] || '',
      _epoch: row['_epoch'] || '',
      _person: row['_person'] || '',
      _comm_for_profile_bib: row['_comm_for_profile_bib'] || '',
      language: row['language'] || '',
      _lang_der: row['_lang_der'] || '',

      ref_bib_keys: row['ref_bib_keys'] || '',
      references_asset_url: row['references_asset_url'] || '',
      _further_refs: row['_further_refs'] || '',
      further_references_asset_url: row['further_references_asset_url'] || '',
      _depends_on: row['_depends_on'] || '',
      external_link: row['external_link'] || '',
      abstract: row['abstract'] || '',
      assigned_authors: row['assigned_authors'] || '',
      cover_picture_asset: row['cover_picture_asset'] || '',
      pdf1_asset: row['pdf1_asset'] || '',
      pdf1_availability: row['pdf1_availability'] || '',
      pdf2_asset: row['pdf2_asset'] || '',
      pdf2_availability: row['pdf2_availability'] || '',
      pdf3_asset: row['pdf3_asset'] || '',
      pdf3_availability: row['pdf3_availability'] || '',
      additional_material: row['additional_material'] || '',
      _refs_in_xml: row['_refs_in_xml'] || '',
      breadcrumb_key: row['breadcrumb_key'] || '',
      rejected_at: row['rejected_at'] || '',

      status: '',
      changes_made: '',
      error_message: '',
      error_trace: '',
      warning_messages: '',
      original_order: '',
      result_order: '',
    }


    begin

      # Control
      Rails.logger.info("Processing #{ENTITY_NAME}: Control")
      supported_requests = ['POST', 'UPDATE', 'GET', 'DELETE', 'AD HOC']

      req = subreport[:_request].strip.upcase
      req_err = "Z_ERROR -- #{req}"

      if req.blank?
        subreport[:status] = ""
        subreport[:warning_messages] += " ::: Request is blank. Skipping."
        next
      else
        unless supported_requests.include?(req)
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "Unsupported request '#{req}'. Skipping"
          subreport[:error_trace] = "#{FILE_NAME}.rb::main::Control::Main"
          next
        end
      end

      id = subreport[:id].strip
      entity_key = subreport[KEY].strip

      title = subreport[:title].strip

      if req == 'POST'
        if title.blank? || entity_key.blank?
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "Need title and entity_key for POST. Skipping"
          subreport[:error_trace] = "#{FILE_NAME}::main::Control::POST"

          next
        end
        retrieved = MODEL.where(KEY => entity_key)

        if retrieved.present?
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "#{MODEL_NAME} with key '#{entity_key}' already exists. Skipping"
          subreport[:error_trace] = "#{FILE_NAME}::main::Control::POST"

          next
        end
      end

      if ['UPDATE', 'GET', 'DELETE', 'AD HOC'].include?(req)
        if id.blank? && entity_key.blank?
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "Need ID or #{KEY_NAME} for '#{req}'. Skipping"
          subreport[:error_trace] = "#{FILE_NAME}::main::Control::UPDATE-GET-DELETE"

          next
        end
      end

      entity_display_name = title.blank? ? (entity_key.blank? ? id : entity_key) : title

      # Parsing
      Rails.logger.info("Processing #{ENTITY_NAME} '#{entity_display_name}': Parsing")

      # Parse published field as boolean for model
      published_str = subreport[:published].strip.upcase
      published = nil
      unless published_str.blank?
        if published_str == 'PUBLISHED'
          published = true
        elsif published_str == 'UNPUBLISHED'
          published = false
        else
          # Handle legacy boolean values
          published = ['TRUE', '1', 'YES', 'T'].include?(published_str)
        end
      end

      # Parse hidden field as boolean
      hidden_raw = subreport[:hidden].strip.downcase
      hidden = ['true', 'yes', '1'].include?(hidden_raw)

      # Parse url_prefix
      url_prefix = subreport[:url_prefix].strip

      # Validate external_link URL
      external_link_str = subreport[:external_link].to_s.strip
      external_link = ""
      unless external_link_str.blank?
        # Validate URL format
        unless external_link_str.start_with?("http://") || external_link_str.start_with?("https://")
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "external_link '#{external_link_str}' is not a valid URL. Must start with http:// or https://"
          subreport[:error_trace] = "#{FILE_NAME}::main::Parsing::external_link"
          next
        end

        # Validate URI format
        begin
          uri = URI.parse(external_link_str)
          unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)
            subreport[:_request] = req_err
            subreport[:status] = "error"
            subreport[:error_message] = "external_link '#{external_link_str}' is not a valid HTTP/HTTPS URL"
            subreport[:error_trace] = "#{FILE_NAME}::main::Parsing::external_link"
            next
          end
          external_link = external_link_str
        rescue URI::InvalidURIError => e
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "external_link '#{external_link_str}' is not a valid URL: #{e.message}"
          subreport[:error_trace] = "#{FILE_NAME}::main::Parsing::external_link"
          next
        end
      end

      # Parse authors list
      assigned_authors = parse_authors_list(subreport[:assigned_authors])

      # Parse supervisors list (comma-separated profile slugs)
      supervisor_slugs = parse_authors_list(subreport[:supervisors])

      # Parse open_access field as boolean for model
      open_access_str = subreport[:open_access].strip.upcase
      open_access = nil
      unless open_access_str.blank?
        open_access = ['TRUE', '1', 'YES', 'T', 'OPEN ACCESS'].include?(open_access_str)
      end

      # Parse pub_type field - validate against MODEL::PUB_TYPES constant
      pub_type_str = subreport[:pub_type].strip
      pub_type = nil
      unless pub_type_str.blank?
        # Check if the provided pub_type is valid
        unless MODEL::PUB_TYPES.include?(pub_type_str)
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "Invalid pub_type '#{pub_type_str}'. Must be one of: #{MODEL::PUB_TYPES.join(', ')}"
          subreport[:error_trace] = "#{FILE_NAME}::main::Parsing::pub_type"
          next
        end
        pub_type = pub_type_str
      end

      # Parse spps_type field - validate against MODEL::SPPS_TYPES constant
      spps_type_str = subreport[:spps_type].strip
      spps_type = nil
      unless spps_type_str.blank?
        unless MODEL::SPPS_TYPES.include?(spps_type_str)
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "Invalid spps_type '#{spps_type_str}'. Must be one of: #{MODEL::SPPS_TYPES.join(', ')}"
          subreport[:error_trace] = "#{FILE_NAME}::main::Parsing::spps_type"
          next
        end
        spps_type = spps_type_str
      end

      # Parse work_type field - validate against MODEL::WORK_TYPES constant
      work_type_str = subreport[:work_type].strip
      work_type = nil
      unless work_type_str.blank?
        unless MODEL::WORK_TYPES.include?(work_type_str)
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "Invalid work_type '#{work_type_str}'. Must be one of: #{MODEL::WORK_TYPES.join(', ')}"
          subreport[:error_trace] = "#{FILE_NAME}::main::Parsing::work_type"
          next
        end
        work_type = work_type_str
      end

      # Parse pdf_availability fields - validate against MODEL::PDF_AVAILABILITY_TYPES constant
      pdf_availabilities = {}
      [1, 2, 3].each do |n|
        avail_str = subreport[:"pdf#{n}_availability"].strip
        pdf_availabilities[n] = nil
        unless avail_str.blank?
          unless MODEL::PDF_AVAILABILITY_TYPES.include?(avail_str)
            subreport[:_request] = req_err
            subreport[:status] = "error"
            subreport[:error_message] = "Invalid pdf#{n}_availability '#{avail_str}'. Must be one of: #{MODEL::PDF_AVAILABILITY_TYPES.join(', ')}"
            subreport[:error_trace] = "#{FILE_NAME}::main::Parsing::pdf#{n}_availability"
            next
          end
          pdf_availabilities[n] = avail_str
        end
      end

      # Setup
      Rails.logger.info("Processing #{ENTITY_NAME} '#{entity_display_name}': Setup")

      # Asset fields with their asset_type — must match portal's AssetUrlService.generate calls
      # See portal/legacy/app/controllers/publications_controller.rb
      asset_fields = {
        pure_html_asset:              { raw: subreport[:pure_html_asset].strip,              asset_type: :html },
        cover_picture_asset:          { raw: subreport[:cover_picture_asset].strip,          asset_type: :image },
        pdf1_asset:                   { raw: subreport[:pdf1_asset].strip,                   asset_type: :pdf },
        pdf2_asset:                   { raw: subreport[:pdf2_asset].strip,                   asset_type: :pdf },
        pdf3_asset:                   { raw: subreport[:pdf3_asset].strip,                   asset_type: :pdf },
        references_asset_url:         { raw: subreport[:references_asset_url].strip,         asset_type: :html },
        further_references_asset_url: { raw: subreport[:further_references_asset_url].strip, asset_type: :html },
      }

      # Process each asset field: 'empty' sentinel for blank, else keep raw value
      asset_fields.each do |key, info|
        info[:unprocessed] = info[:raw].blank? ? 'empty' : info[:raw]
      end

      if ['POST', 'UPDATE', 'AD HOC'].include?(req)

        # Check each asset URL resolves using the same asset_type the portal uses
        error_urls = []
        asset_fields.each do |key, info|
          next if info[:unprocessed] == 'empty'

          processed_url = process_asset_urls(info[:unprocessed]).first.to_s.strip
          check = check_asset_urls_resolve([processed_url], asset_type: info[:asset_type])

          if check[:status] != 'success'
            error_urls << "#{key}: #{info[:unprocessed]}"
          end
        end

        if error_urls.any?
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "The following asset URLs could not be resolved (with portal-matching asset_type): #{error_urls.join(', ')}"
          subreport[:error_trace] = "#{FILE_NAME}::main::Setup::asset_url_check"
          next
        end

      end

      processed_pure_html_asset = process_asset_urls(asset_fields[:pure_html_asset][:unprocessed]).first.to_s.strip
      processed_cover_picture_asset = process_asset_urls(asset_fields[:cover_picture_asset][:unprocessed]).first.to_s.strip
      processed_pdf1_asset = process_asset_urls(asset_fields[:pdf1_asset][:unprocessed]).first.to_s.strip
      processed_pdf2_asset = process_asset_urls(asset_fields[:pdf2_asset][:unprocessed]).first.to_s.strip
      processed_pdf3_asset = process_asset_urls(asset_fields[:pdf3_asset][:unprocessed]).first.to_s.strip
      processed_references_asset_url = process_asset_urls(asset_fields[:references_asset_url][:unprocessed]).first.to_s.strip
      processed_further_references_asset_url = process_asset_urls(asset_fields[:further_references_asset_url][:unprocessed]).first.to_s.strip


      entity = nil
      if ['UPDATE', 'GET', 'DELETE', 'AD HOC'].include?(req)
        entity_by_id = MODEL.find_by(id: id)
        entity_by_key = MODEL.find_by(KEY => entity_key)

        if entity_by_id.nil? && entity_by_key.nil?
          Rails.logger.error("#{MODEL_NAME} with ID '#{id}' or #{KEY_NAME} '#{entity_key} not found. Skipping")
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "#{MODEL_NAME} with ID '#{id}' or #{KEY_NAME} '#{entity_key} not found. Skipping"
          subreport[:error_trace] = "#{FILE_NAME}::main::Setup::UPDATE-GET-DELETE"
          next
        end

        if entity_by_id && entity_by_key && entity_by_id.id != entity_by_key.id
          Rails.logger.error("Both #{MODEL_NAME} with ID '#{id}' and #{KEY_NAME} '#{entity_key}' found, but they are not the same. Skipping")
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "Both #{MODEL_NAME} with ID '#{id}' and #{KEY_NAME} '#{entity_key}' found, but they are not the same: found by_id: [[ #{entity_by_id.id}, #{entity_by_id[KEY]} ]], found by_key: [[ #{entity_by_key.id}, #{entity_by_key[KEY]} ]]. Skipping"
          subreport[:error_trace] = "#{FILE_NAME}::main::Setup::UPDATE-GET-DELETE"
          next
        end

        if entity_by_id
          entity = entity_by_id
        else
          entity = entity_by_key
        end

      end


      # Execution
      Rails.logger.info("Processing #{ENTITY_NAME} '#{entity_display_name}': Execution")

      if req == 'DELETE'
        entity.destroy!  # destroy (not delete) so dependent records such as publication_authors are removed too

        entity_present = MODEL.find_by(id: id).present?

        if entity_present
          subreport[:_request] = req_err
          subreport[:status] = "error"
          subreport[:error_message] = "#{MODEL_NAME} with ID '#{id}' was not deleted for an unknown reason. Skipping"
          subreport[:error_trace] = "#{FILE_NAME}::main::Execution::DELETE"
          next
        else
          subreport[:id] = ''
          subreport[KEY] = ''
          subreport[:link] = ''
          subreport[:status] = "success"
          subreport[:changes_made] = "#{MODEL_NAME.upcase} WAS DELETED IN THE SERVER"
          next
        end
      end

      if req == "POST"

        entity = MODEL.new(
          KEY => entity_key,
        )

      end

      if ['UPDATE', 'GET'].include?(req)

        old_entity_key = entity[KEY]

        # Get current authors for comparison
        old_authors = entity.publication_authors.order(:position).map { |pa| pa.profile.slug }.join(',')

        old_entity = {
          _incoming: subreport[:_incoming],
          _sort: subreport[:_sort],
          id: subreport[:id],
          published: entity.published ? 'PUBLISHED' : 'UNPUBLISHED',
          hidden: entity.hidden? ? 'TRUE' : 'FALSE',
          name: entity.name || '',
          pre_headline: entity.pre_headline || '',
          title: entity.title || '',
          lead_text: entity.lead_text || '',
          embedded_html_base_name: subreport[:embedded_html_base_name],
          date: entity.date || '',
          KEY => old_entity_key,
          url_prefix: entity.url_prefix,
          open_access: entity.open_access ? 'TRUE' : 'FALSE',
          pub_type: entity.pub_type || '',
          link: get_entity_link(old_entity_key, entity.url_prefix),
          _request: subreport[:_request],
          bibkey: entity.bibkey || '',
          pure_html_asset: entity.pure_html_asset || '',
          doi: entity.doi || '',
          spps_type: entity.spps_type || '',
          spps_type_other: entity.spps_type_other || '',
          work_type: entity.work_type || '',
          work_type_other: entity.work_type_other || '',
          institution: entity.institution || '',
          institution_other: entity.institution_other || '',
          supervisors: resolve_supervisor_ids_to_slugs(entity.supervisor_profile_ids),
          supervisors_others: entity.supervisor_other || '',
          ects: entity.ects.present? ? entity.ects.to_s : '',
          mark: entity.mark.present? ? entity.mark.to_s : '',
          mark_max: entity.mark_max.present? ? entity.mark_max.to_s : '',
          distinction: entity.distinction || '',
          embedded_content_asset_url: entity.embedded_content_asset_url || '',
          created_at: entity.created_at.nil? ? '' : entity.created_at.strftime('%Y-%m-%d'),

          _kw_level1: subreport[:_kw_level1],
          _kw_level2: subreport[:_kw_level2],
          _kw_level3: subreport[:_kw_level3],
          _epoch: subreport[:_epoch],
          _person: subreport[:_person],
          _comm_for_profile_bib: subreport[:_comm_for_profile_bib],
          language: subreport[:language],
          _lang_der: subreport[:_lang_der],

          ref_bib_keys: entity.ref_bib_keys || '',
          references_asset_url: entity.references_asset_url || '',
          _further_refs: subreport[:_further_refs],
          further_references_asset_url: entity.further_references_asset_url || '',
          _depends_on: subreport[:_depends_on],
          external_link: entity.external_link.to_s.strip || '',
          abstract: entity.abstract || '',
          assigned_authors: old_authors,
          cover_picture_asset: entity.cover_picture_asset || '',
          pdf1_asset: entity.pdf1_asset || '',
          pdf1_availability: entity.pdf1_availability || 'missing',
          pdf2_asset: entity.pdf2_asset || '',
          pdf2_availability: entity.pdf2_availability || 'missing',
          pdf3_asset: entity.pdf3_asset || '',
          pdf3_availability: entity.pdf3_availability || 'missing',
          additional_material: subreport[:additional_material],
          _refs_in_xml: subreport[:_refs_in_xml],
          breadcrumb_key: entity.breadcrumb_key || '',
          rejected_at: entity.rejected_at&.iso8601 || '',
          status: '',
          changes_made: '',
          error_message: '',
          error_trace: '',
          warning_messages: '',
          original_order: '',
          result_order: '',
        }

      end

      if req == "UPDATE" || req == "POST"

        entity[KEY] = entity_key
        entity.published = published unless published.nil?
        entity.hidden = hidden
        entity.url_prefix = url_prefix
        entity.name = subreport[:name].to_s.strip
        entity.pre_headline = subreport[:pre_headline].to_s.strip
        entity.title = title
        entity.lead_text = subreport[:lead_text].to_s.strip
        entity.abstract = subreport[:abstract].to_s.strip

        entity.bibkey = subreport[:bibkey].to_s.strip
        entity.pure_html_asset = processed_pure_html_asset
        entity.doi = subreport[:doi].to_s.strip
        entity.open_access = open_access unless open_access.nil?
        entity.pub_type = pub_type unless pub_type.nil?
        entity.date = subreport[:date].to_s.strip
        entity.spps_type = spps_type unless spps_type.nil?
        entity.spps_type_other = subreport[:spps_type_other].to_s.strip
        entity.work_type = work_type unless work_type.nil?
        entity.work_type_other = subreport[:work_type_other].to_s.strip
        entity.institution = subreport[:institution].to_s.strip
        entity.supervisor_other = subreport[:supervisors_others].to_s.strip
        entity.embedded_content_asset_url = subreport[:embedded_content_asset_url].to_s.strip

        entity.ref_bib_keys = subreport[:ref_bib_keys].to_s.strip
        entity.references_asset_url = processed_references_asset_url
        entity.further_references_asset_url = processed_further_references_asset_url

        entity.external_link = external_link

        entity.cover_picture_asset = processed_cover_picture_asset
        entity.pdf1_asset = processed_pdf1_asset
        entity.pdf1_availability = pdf_availabilities[1] unless pdf_availabilities[1].nil?
        entity.pdf2_asset = processed_pdf2_asset
        entity.pdf2_availability = pdf_availabilities[2] unless pdf_availabilities[2].nil?
        entity.pdf3_asset = processed_pdf3_asset
        entity.pdf3_availability = pdf_availabilities[3] unless pdf_availabilities[3].nil?

        breadcrumb_key = subreport[:breadcrumb_key].to_s.strip
        entity.breadcrumb_key = breadcrumb_key.blank? ? nil : breadcrumb_key

        rejected_at_str = subreport[:rejected_at].to_s.strip
        if rejected_at_str.blank?
          entity.rejected_at = nil
        else
          parsed_rejected_at = Time.zone.parse(rejected_at_str) rescue nil
          raise ArgumentError, "Invalid rejected_at '#{rejected_at_str}'. Use ISO 8601, e.g. 2026-09-20T12:00:00Z" if parsed_rejected_at.nil?
          entity.rejected_at = parsed_rejected_at
        end

        entity.save!

        # Process authors after saving the entity
        if assigned_authors.any?
          authors_result = process_publication_authors(entity, assigned_authors)

          if authors_result[:warnings].any?
            subreport[:warning_messages] += " ::: Authors: #{authors_result[:warnings].join('; ')}"
          end

          if authors_result[:errors].any?
            subreport[:status] = "partial error"
            subreport[:error_message] += " ::: Authors: #{authors_result[:errors].join('; ')}"
          end
        end

        # Process supervisors after saving the entity
        if supervisor_slugs.any?
          supervisors_result = resolve_supervisor_slugs_to_ids(supervisor_slugs)
          entity.supervisor_profile_ids = supervisors_result[:ids]
          entity.save!

          if supervisors_result[:warnings].any?
            subreport[:warning_messages] += " ::: Supervisors: #{supervisors_result[:warnings].join('; ')}"
          end
        end
      end

      # Update report
      Rails.logger.info("Processing #{ENTITY_NAME} '#{entity_display_name}': Updating report")


      #######
      # AD HOC
      # Special request not to be commited
      #######

      if req == 'AD HOC'
        # AD HOC: Only update the hidden field
        hidden_raw = subreport[:hidden].strip.downcase
        new_hidden = ['true', 'yes', '1'].include?(hidden_raw)
        old_hidden = entity.hidden?
        entity.hidden = new_hidden
        entity.save!
        subreport[:status] = 'success'
        subreport[:hidden] = entity.hidden? ? 'TRUE' : 'FALSE'
        if old_hidden != new_hidden
          subreport[:changes_made] = "hidden: {{ #{old_hidden ? 'TRUE' : 'FALSE'} }} => {{ #{new_hidden ? 'TRUE' : 'FALSE'} }}"
        end
        next
      end


      ############
      # REPORT
      ############
      updated_entity = MODEL.find_by(id: entity.id)

      new_link = get_entity_link(updated_entity[KEY], updated_entity.url_prefix)

      # Get current authors for report
      current_authors = updated_entity.publication_authors.order(:position).map { |pa| pa.profile.slug }.join(',')

      unprocessed_references_asset_url = updated_entity.references_asset_url.blank? ? 'empty' : updated_entity.references_asset_url
      unprocessed_further_references_asset_url = updated_entity.further_references_asset_url.blank? ? 'empty' : updated_entity.further_references_asset_url


      pure_html_url = updated_entity.pure_html_asset.to_s.strip || ''
      unprocessed_pure_html_asset = pure_html_url.blank? ? 'empty' : unprocess_asset_urls([pure_html_url]).strip

      cover_pic_url = updated_entity.cover_picture_asset.to_s.strip || ''
      unprocessed_cover_picture_asset = cover_pic_url.blank? ? 'empty' : unprocess_asset_urls([cover_pic_url]).strip

      pdf1_url = updated_entity.pdf1_asset.to_s.strip || ''
      unprocessed_pdf1_asset = pdf1_url.blank? ? 'empty' : unprocess_asset_urls([pdf1_url]).strip

      pdf2_url = updated_entity.pdf2_asset.to_s.strip || ''
      unprocessed_pdf2_asset = pdf2_url.blank? ? 'empty' : unprocess_asset_urls([pdf2_url]).strip

      pdf3_url = updated_entity.pdf3_asset.to_s.strip || ''
      unprocessed_pdf3_asset = pdf3_url.blank? ? 'empty' : unprocess_asset_urls([pdf3_url]).strip

      subreport.merge!({
        id: "#{updated_entity.id}".strip,
        published: updated_entity.published ? 'PUBLISHED' : 'UNPUBLISHED',
        hidden: updated_entity.hidden? ? 'TRUE' : 'FALSE',
        name: updated_entity.name.to_s.strip || '',
        pre_headline: updated_entity.pre_headline.to_s.strip || '',
        title: updated_entity.title.to_s.strip || '',
        lead_text: updated_entity.lead_text.to_s.strip || '',
        date: updated_entity.date.to_s.strip || '',
        KEY => updated_entity[KEY].strip,
        url_prefix: updated_entity.url_prefix,
        open_access: updated_entity.open_access ? 'TRUE' : 'FALSE',
        pub_type: updated_entity.pub_type.to_s.strip || '',
        link: new_link,

        bibkey: updated_entity.bibkey.to_s.strip || '',
        pure_html_asset: unprocessed_pure_html_asset,
        doi: updated_entity.doi.to_s.strip || '',
        spps_type: updated_entity.spps_type.to_s.strip || '',
        spps_type_other: updated_entity.spps_type_other.to_s.strip || '',
        work_type: updated_entity.work_type.to_s.strip || '',
        work_type_other: updated_entity.work_type_other.to_s.strip || '',
        institution: updated_entity.institution.to_s.strip || '',
        institution_other: updated_entity.institution_other.to_s.strip || '',
        supervisors: resolve_supervisor_ids_to_slugs(updated_entity.supervisor_profile_ids),
        supervisors_others: updated_entity.supervisor_other.to_s.strip || '',
        ects: updated_entity.ects.present? ? updated_entity.ects.to_s : '',
        mark: updated_entity.mark.present? ? updated_entity.mark.to_s : '',
        mark_max: updated_entity.mark_max.present? ? updated_entity.mark_max.to_s : '',
        distinction: updated_entity.distinction.to_s.strip || '',
        embedded_content_asset_url: updated_entity.embedded_content_asset_url.to_s.strip,

        created_at: updated_entity.created_at.nil? ? '' : updated_entity.created_at.strftime('%Y-%m-%d'),

        ref_bib_keys: updated_entity.ref_bib_keys.to_s.strip || '',
        references_asset_url: unprocessed_references_asset_url,
        further_references_asset_url: unprocessed_further_references_asset_url,

        external_link: updated_entity.external_link.to_s.strip || '',
        abstract: updated_entity.abstract.to_s.strip || '',

        assigned_authors: current_authors,
        cover_picture_asset: unprocessed_cover_picture_asset,
        pdf1_asset: unprocessed_pdf1_asset,
        pdf1_availability: updated_entity.pdf1_availability || 'missing',
        pdf2_asset: unprocessed_pdf2_asset,
        pdf2_availability: updated_entity.pdf2_availability || 'missing',
        pdf3_asset: unprocessed_pdf3_asset,
        pdf3_availability: updated_entity.pdf3_availability || 'missing',

        breadcrumb_key: updated_entity.breadcrumb_key || '',
        rejected_at: updated_entity.rejected_at&.iso8601 || '',
      })

      subreport[:status] = 'success'


      ############
      # COMPLEX TASKS ON UPDATE AND POST
      ############

      if req == "UPDATE" || req == "POST"
        ## If some complext task is added and it fails, the status should be "partial error" and the request "... PARTIAL"

        ## Saving
        #entity.save!
        #entity.publish!
      end


      ############
      # CHANGES MADE
      ############

      if ['UPDATE', 'GET', 'AD HOC'].include?(req)
        changes = []
        subreport.each do |key, value|
          if old_entity[key] != value && key != :changes_made && key != :status && key != :error_message && key != :error_trace && key != :_request && key != :warning_messages && key != :result_order && key != :original_order
            # Skip if both old and new values are empty
            unless old_entity[key].to_s.empty? && value.to_s.empty?
              changes << "#{key}: {{ #{old_entity[key]} }} => {{ #{value} }}"
            end
          end
        end
        subreport[:changes_made] = changes.join(' ;;; ')
      end

      Rails.logger.info("Processing #{ENTITY_NAME} '#{subreport[KEY]}': Success!")
      subreport[:_request] = "Z_SUCCESS -- #{req}"


    rescue => e
      error_message = "#{e.class} :: #{e.message}"
      Rails.logger.error("Processing #{ENTITY_NAME}: Unhandled error!: #{error_message}")
      subreport[:_request] = req_err
      subreport[:status] = 'unhandled error'
      subreport[:error_message] = error_message
      subreport[:error_trace] = e.backtrace.join(" ::: ")

    ensure
      report << subreport
      Rails.logger.info("Processing #{ENTITY_NAME}: Done!. Processed lines so far: #{processed_lines + 1} of #{total_lines}")
      processed_lines += 1
      progress.tick(subreport[:status], subreport[:error_message])
    end

  end

  progress.finish


  ############
  # REPORT
  ############

  report.each_with_index do |subreport, index|
    subreport[:original_order] = index + 1
  end

  status_ordering = {
    'success' => 1,
    'partial error' => 2,
    'error' => 3,
    'unhandled error' => 4,
    'not started' => 5,
  }

  report.sort_by! { |subreport| status_ordering[subreport[:status]] || 9999 }
  report.each_with_index do |subreport, index|
    subreport[:result_order] = index + 1
  end

  report.sort_by! { |subreport| subreport[:original_order] }

  generate_csv_report(report, TABLE_NAME)

end



if ARGV[0].blank?
  log_level = ""

else
  log_level = ARGV[0]
end

main("portal-tasks/#{TABLE_NAME}.csv", log_level)
