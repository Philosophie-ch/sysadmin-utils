require_relative 'utils'
require_relative 'tag_tools'

# Tag handling functions (tag_columns_to_array, tag_array_to_columns)
# are now in lib/tag_tools.rb for sharing between pages and publications

def forced_intro_element(page)
  intro_element = page.intro_element

  if intro_element.blank?
    forced_intro_element = page.elements.filter { |element| element.name.include?('intro') }

    if forced_intro_element.blank?
      return nil
    end

    return forced_intro_element.first

  else
    return intro_element
  end

end



############
# Assets related functions
############

ELEMENT_NAME_AND_URL_FIELD_MAP = {
  "intro": "picture_asset_url",
  "audio_block": "audio_asset_url",
  "video_block": "video_asset_url",
  "pdf_block": "pdf_asset_url",
  "picture_block": "picture_asset_url",
  "text_and_picture": "picture_asset_url",
  "box": "picture_asset_url",
}

# The asset_type the portal's element views pass to AssetUrlService.generate (it appends the default extension)
ELEMENT_NAME_AND_ASSET_TYPE_MAP = {
  "intro": :image,
  "audio_block": :audio,
  "video_block": :video,
  "pdf_block": :pdf,
  "picture_block": :image,
  "text_and_picture": :image,
  "box": :image,
}

ELEMENTS_NOT_IN_ASIDE_COLUMN = ['intro', 'note_intro']

UNIQUE_ELEMENTS = ['intro', 'note_intro']

ELEMENTS_TO_SKIP_ON_SET = ['box']

class ElementNameNotRegistered < StandardError; end
class ElementNameUrlFieldCombinationError < StandardError; end

def validate_element_name_and_url_field_combination(element_name, url_field)

  unless ELEMENT_NAME_AND_URL_FIELD_MAP.keys.include?(element_name.to_sym)
    raise ElementNameNotRegistered, "Element name '#{element_name}' is not registered"
  end

  unless ELEMENT_NAME_AND_URL_FIELD_MAP[element_name.to_sym] == url_field
    raise ElementNameUrlFieldCombinationError, "'#{url_field}' is not the registered URL field for element '#{element_name}'"
  end

end


def _get_asset_blocks(page, element_name, url_field_name)
    asset_blocks_main_body = []
    asset_blocks_aside_column = []

    if element_name != 'box'

      if element_name == 'intro'

        intro_element = forced_intro_element(page)
        asset_blocks_main_body = intro_element ? [intro_element] : []

      else
        asset_blocks_main_body = page&.elements&.filter { |element| element.name == "#{element_name}" }

      end


      unless ELEMENTS_NOT_IN_ASIDE_COLUMN.include?(element_name)
        aside_column = Alchemy::Element.where(parent_element_id: nil, page_id: page.id, name: "aside_column").first

        unless aside_column.blank?
          asset_blocks_aside_column = aside_column.nested_elements&.filter { |element| element.name == "#{element_name}" }
        end
      end

    else
      # There's a 'boxes' element which has nested 'box', 'large_box', and 'xlarge_box' elements
      # Fortunately, we cannot have boxes in the aside column

      boxes_element = page&.elements&.find { |element| element.name == 'boxes' }

      unless boxes_element.blank?
        asset_blocks_main_body = boxes_element.nested_elements&.filter { |element| element.name == "box" || element.name == "large_box" || element.name == "xlarge_box" }
      end

    end

    asset_blocks = asset_blocks_main_body + asset_blocks_aside_column

    return asset_blocks
end


def get_asset_names(page, element_name, url_field_name)

  validate_element_name_and_url_field_combination(element_name, url_field_name)

  asset_blocks = _get_asset_blocks(page, element_name, url_field_name)

  asset_asset_urls = asset_blocks&.flat_map do |asset_block|
    essence = asset_block&.contents&.filter { |content| content.name == "#{url_field_name}" }&.first&.essence

    if essence
      if essence.body.blank?
        "empty"
      else
        essence.body
      end
    else
      "empty"
    end
  end

  unprocessed_urls = unprocess_asset_urls(asset_asset_urls)

  return unprocessed_urls

end

# The media columns are read-only: UPDATE and POST ignore them, the report shows what the page displays.
# Article and info pages with a page body are rendered from its document; other pages from the old elements.
MEDIA_COLUMN_ELEMENTS = {
  audio_assets: "audio_block",
  video_assets: "video_block",
  pdf_assets: "pdf_block",
  picture_assets: "picture_block",
  text_and_picture_assets: "text_and_picture",
}

# text_and_picture has no node of its own in the document: its picture becomes an image node (picture_assets)
MEDIA_COLUMN_BODY_NODES = {
  audio_assets: "audio",
  video_assets: "video",
  pdf_assets: "pdf",
  picture_assets: "image",
}

def rendered_from_body?(page)
  %w[article info].include?(page.page_layout) && page.page_body&.html.present?
end

# Asset names of the document's nodes of one type, in page order, in the same format as get_asset_names
def get_body_asset_names(page, node_type)
  urls = []
  collect = lambda do |node|
    case node
    when Hash
      if node['type'] == node_type
        attrs = node['attrs'] || {}
        urls << (attrs['asset_url'].presence || attrs['external_url'].presence || "empty")
      end
      collect.call(node['content']) if node['content']
    when Array
      node.each { |child| collect.call(child) }
    end
  end
  collect.call(page.page_body.document)
  unprocess_asset_urls(urls)
end

def get_media_columns(page)
  from_body = rendered_from_body?(page)
  MEDIA_COLUMN_ELEMENTS.map do |column, element_name|
    value = if from_body
      MEDIA_COLUMN_BODY_NODES[column] ? get_body_asset_names(page, MEDIA_COLUMN_BODY_NODES[column]) : ""
    else
      get_asset_names(page, element_name, ELEMENT_NAME_AND_URL_FIELD_MAP[element_name.to_sym])
    end
    [column, value]
  end.to_h
end


class AssetBlocksAndUrlsMismatch < StandardError; end

def _set_asset_blocks(page, asset_urls, element_name, url_field_name)
    # Checks both in the main body and in the aside column, in order
    # Main body's elements first, top to bottom, then aside column's elements, top to bottom
    asset_blocks = _get_asset_blocks(page, element_name, url_field_name)

    if asset_blocks == [] && asset_urls.all? { |url| url.to_s.strip.empty? }
      return 'success'
    end

    if asset_urls.length != asset_blocks.length
      raise AssetBlocksAndUrlsMismatch, "Number of #{element_name}s and number of URLs do not match. Found #{asset_blocks.length} #{element_name} blocks but #{asset_urls.length} URLs/asset names."
    end

    asset_blocks.zip(asset_urls).each do |asset_block, asset_url|
      essence = asset_block&.contents&.filter { |content| content.name == "#{url_field_name}" }&.first&.essence
      if essence
        essence.update(body: asset_url)

      else
        if asset_block

          Rails.logger.warn("#{element_name} block: '#{url_field_name}' field not found for #{element_name} block. Creating...")
          new_essence_text = Alchemy::EssenceText.create(body: asset_url)
          asset_block.contents.create(
            name: url_field_name,
            essence: new_essence_text
          )
          asset_block.save!
        else
          Rails.logger.error("Asset block is nil while setting asset blocks for element '#{element_name}'. This should never happen.")
          return 'error'
        end
      end
    end

    page.save!

    return 'success'
end


def set_asset_blocks(page, unprocessed_asset_urls, element_name, url_field_name)
  report = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }
  begin

    validate_element_name_and_url_field_combination(element_name, url_field_name)

    if UNIQUE_ELEMENTS.include?(element_name) && ["", nil].include?(unprocessed_asset_urls)
      asset_processed_urls = [""]
    else
      asset_processed_urls = process_asset_urls(unprocessed_asset_urls)
    end

    asset_urls_check = check_asset_urls_resolve(asset_processed_urls, asset_type: ELEMENT_NAME_AND_ASSET_TYPE_MAP[element_name.to_sym])

    if asset_urls_check[:status] != 'success'
      report[:status] = 'url error'
      report[:error_message] = asset_urls_check[:error_message]
      report[:error_trace] = asset_urls_check[:error_trace]
      return report
    end

    set_asset_blocks_response = _set_asset_blocks(page, asset_processed_urls, element_name, url_field_name)

    if set_asset_blocks_response == 'success'
      report[:status] = 'success'
      return report
    else
      report[:status] = 'error'
      report[:error_message] = "Unknown error while setting asset blocks. Check logs for more details."
      report[:error_trace] = "pages_tasks.rb::set_asset_blocks"
      return report
    end

  rescue => e
    report[:status] = 'unhandled error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    return report
  end

end



############
# Intro pictures
############

class ImageFileUrlNotProvided < StandardError; end
def generate_picture_show_url(image_file_url)

  if image_file_url.blank? || image_file_url.nil?
    return nil
  end

  return "https://philosophie.ch#{image_file_url}"
end


# deprecated
def get_intro_image_show_url(page)
  intro_elements = ['intro', 'event_intro', 'call_for_papers_intro', 'job_intro']

  page.elements.each do |element|
    next unless intro_elements.include?(element.name)

    has_intro_picture = element.contents&.any? { |content| content.essence.is_a?(Alchemy::EssencePicture) }

    if has_intro_picture
      picture_image_file_url = element.contents&.find { |content| content.essence.is_a?(Alchemy::EssencePicture) }&.essence&.picture&.image_file&.url
      return picture_image_file_url.blank? ? '' : generate_picture_show_url(picture_image_file_url)
    end
  end

  ""

end

#deprecated
def get_intro_image_portal(page)
  intro_elements = ['intro', 'event_intro', 'call_for_papers_intro', 'job_intro']

  page.elements.each do |element|
    next unless intro_elements.include?(element.name)

    has_intro_picture = element.contents&.any? { |content| content.essence.is_a?(Alchemy::EssencePicture) }

    if has_intro_picture
      picture = element.contents&.find { |content| content.essence.is_a?(Alchemy::EssencePicture) }&.essence&.picture&.image_file_name
      return picture.blank? ? '' : picture
    end
  end

  ""
end

# deprecated
def get_intro_image_portal_raw_filename(page)
  intro_elements = ['intro', 'event_intro', 'call_for_papers_intro', 'job_intro']

  page.elements.each do |element|
    next unless intro_elements.include?(element.name)

    has_intro_picture = element.contents&.any? { |content| content.essence.is_a?(Alchemy::EssencePicture) }

    if has_intro_picture
      picture = element.contents&.find { |content| content.essence.is_a?(Alchemy::EssencePicture) }&.essence&.picture&.image_file_uid
      return picture.blank? ? '' : picture
    end
  end

  ""
end

# deprecated
def update_intro_image_portal(page, image_file_name)
  result = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }
  begin

    if image_file_name.blank? || image_file_name.nil? || image_file_name.empty? || image_file_name.strip == ''
      Rails.logger.info("Image file name is empty. Skipping...")
      # Just ignore if image_file_name is empty
      result[:status] = 'success'
      return result
    end

    intro_elements = ['intro', 'event_intro', 'call_for_papers_intro', 'job_intro', 'note_intro']

    # Find the picture with the given image_file_name
    new_picture = Alchemy::Picture.find_by(image_file_name: image_file_name)

    if new_picture.nil?
      Rails.logger.error("Picture with image_file_name '#{image_file_name}' not found. Skipping...")
      result[:status] = 'error'
      result[:error_message] = "Picture with image_file_name '#{image_file_name}' not found"
      result[:error_trace] = "pages_tasks.rb::update_intro_image_portal"
      return result
    end

    page.elements.each do |element|
      next unless intro_elements.include?(element.name)

      has_intro_picture = element.contents&.any? { |content| content.essence.is_a?(Alchemy::EssencePicture) }

      if has_intro_picture
        Rails.logger.info("Updating intro block image...")
        content = element.contents.find { |content| content.essence.is_a?(Alchemy::EssencePicture) }
        content.essence.update(picture: new_picture)
        result[:status] = 'success'
        Rails.logger.info("Intro block image updated successfully")
        return result
      end
    end

    result[:status] = 'error'
    result[:error_message] = "No intro picture found"
    result[:error_trace] = "pages_tasks.rb::update_intro_image_portal"
    return result

  rescue => e
    result[:status] = 'unhandled error'
    result[:error_message] = "#{e.class} :: #{e.message}"
    result[:error_trace] = e.backtrace.join(" ::: ")
    return result
  end
end


# Transfer portal-managed intro image to assets server
def transfer_intro_image(page)
  report = { status: 'not started', error_message: '', error_trace: '' }
  begin
    intro_elements = ['intro', 'event_intro', 'call_for_papers_intro', 'job_intro', 'note_intro']
    picture = nil
    essence_picture_content = nil

    page.elements.each do |element|
      next unless intro_elements.include?(element.name)
      content = element.contents&.find { |c| c.essence.is_a?(Alchemy::EssencePicture) }
      if content&.essence&.picture.present?
        picture = content.essence.picture
        essence_picture_content = content
        break
      end
    end

    unless picture
      report[:status] = 'error'
      report[:error_message] = "Page '#{page.urlname}' has no intro picture to transfer"
      report[:error_trace] = "page_tools.rb::transfer_intro_image"
      return report
    end

    source_path = picture.image_file.path

    result = ImageCompressor.compress(source_path, candidate_threshold: "1KB")
    begin
      remote_path = "#{page.urlname}.webp"
      uploaded_path = FilebrowserClient.upload(result.webp_path, remote_path)

      intro_element = forced_intro_element(page)
      url_content = intro_element.contents.find { |c| c.name == "picture_asset_url" }
      if url_content&.essence
        url_content.essence.update!(body: uploaded_path)
      else
        new_essence = Alchemy::EssenceText.create!(body: uploaded_path)
        intro_element.contents.create!(name: "picture_asset_url", essence: new_essence)
      end

      picture_id = picture.id
      Alchemy::EssencePicture.where(picture_id: picture_id).update_all(picture_id: nil)
      picture.destroy!

      report[:status] = 'success'
    ensure
      result.cleanup!
    end

    report
  rescue => e
    report[:status] = 'error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    report
  end
end


NON_WEBP_IMAGE_EXTENSIONS = %w[.jpg .jpeg .png .gif .bmp .tiff .tif].freeze

IMAGE_ELEMENT_TYPES = %w[intro picture_block text_and_picture box].freeze

# Optimize all non-webp image assets on a page to webp.
# Iterates intro, picture_block, text_and_picture, and box elements.
# For each non-webp image: download → compress → upload webp → update essence → verify → rename original.
# Returns a report hash with status, error_message, error_trace, changes_made.
def optimize_page_images_to_webp(page)
  report = { status: 'not started', error_message: '', error_trace: '', changes_made: '' }
  changes = []
  errors = []

  IMAGE_ELEMENT_TYPES.each do |element_name|
    url_field_name = "picture_asset_url"

    begin
      blocks = _get_asset_blocks(page, element_name, url_field_name)
    rescue => e
      errors << "#{element_name}: failed to get blocks: #{e.message}"
      next
    end

    blocks.each do |block|
      compression_result = nil
      tmpdir = nil

      begin
        # Read current asset URL from the element's essence
        url_content = block.contents.find { |c| c.name == url_field_name }
        current_url = url_content&.essence&.body

        if current_url.blank?
          next
        end

        original_relative_path = current_url.gsub('https://assets.philosophie.ch/', '')
        ext = File.extname(original_relative_path).downcase

        unless NON_WEBP_IMAGE_EXTENSIONS.include?(ext)
          next
        end

        original_filename = File.basename(original_relative_path)
        webp_relative_path = original_relative_path.sub(/#{Regexp.escape(ext)}$/i, '.webp')

        Rails.logger.info("Optimizing page image: #{original_relative_path} -> #{webp_relative_path} (element #{block.id}, type #{element_name})")

        webp_full_url = "https://assets.philosophie.ch/#{webp_relative_path}"

        # Download original
        download_url = AssetUrlService.generate(current_url)
        download_failed = false
        begin
          response = fetch_with_redirect(download_url)
          unless response.is_a?(Net::HTTPSuccess)
            download_failed = true
          end
        rescue => dl_err
          Rails.logger.warn("Download failed for #{original_relative_path}: #{dl_err.message}")
          download_failed = true
        end

        if download_failed
          # Original non-webp not found — check if a .webp version already exists
          # (happens when multiple pages share the same image and a previous pass already converted it)
          webp_check = check_asset_urls_resolve([webp_full_url])
          if webp_check[:status] == 'success'
            url_content.essence.update!(body: webp_full_url)
            changes << "#{element_name}[#{block.id}]: #{original_relative_path} => #{webp_full_url} (webp already existed, reused)"
            next
          else
            errors << "#{element_name}[#{block.id}]: download failed and no existing .webp at #{webp_relative_path}"
            next
          end
        end

        tmpdir = Dir.mktmpdir('page_pic_optimize')
        tmp_source_path = File.join(tmpdir, original_filename)
        File.open(tmp_source_path, 'wb') { |f| f.write(response.body) }

        # Compress to webp
        begin
          compression_result = ImageCompressor.compress(tmp_source_path, candidate_threshold: "1KB")
        rescue => comp_err
          Rails.logger.warn("Compression failed for #{original_relative_path}: #{comp_err.message}")
          # Compression failed — check if a .webp version already exists on the assets server
          webp_check = check_asset_urls_resolve([webp_full_url])
          if webp_check[:status] == 'success'
            url_content.essence.update!(body: webp_full_url)
            rename_target = "TO-DELETE-#{original_filename}"
            FilebrowserClient.rename(original_relative_path, rename_target)
            changes << "#{element_name}[#{block.id}]: #{original_relative_path} => #{webp_full_url} (compression failed, webp already existed, original renamed to #{rename_target})"
            next
          else
            errors << "#{element_name}[#{block.id}]: compression failed (#{comp_err.class} :: #{comp_err.message}) and no existing .webp at #{webp_relative_path}"
            next
          end
        end

        # Upload webp
        uploaded_path = FilebrowserClient.upload(compression_result.webp_path, webp_relative_path)

        # Update essence
        url_content.essence.update!(body: uploaded_path)

        # Verify
        verify_result = check_asset_urls_resolve([uploaded_path])
        unless verify_result[:status] == 'success'
          # Rollback
          url_content.essence.update!(body: current_url)
          errors << "#{element_name}[#{block.id}]: webp uploaded but verification failed for #{webp_relative_path}. Rolled back."
          next
        end

        # Rename original for manual cleanup
        rename_target = "TO-DELETE-#{original_filename}"
        FilebrowserClient.rename(original_relative_path, rename_target)

        changes << "#{element_name}[#{block.id}]: #{original_relative_path} => #{uploaded_path} (original renamed to #{rename_target})"

      rescue => e
        errors << "#{element_name}[#{block.id}]: #{e.class} :: #{e.message}"
      ensure
        compression_result&.cleanup!
        FileUtils.rm_rf(tmpdir) if tmpdir && Dir.exist?(tmpdir)
      end
    end
  end

  # Build final report
  if errors.empty? && changes.empty?
    report[:status] = 'skipped'
    report[:error_message] = 'No non-webp images found'
  elsif errors.empty?
    report[:status] = 'success'
    report[:changes_made] = changes.join(' ;; ')
  elsif changes.empty?
    report[:status] = 'error'
    report[:error_message] = errors.join(' ;; ')
    report[:error_trace] = "page_tools.rb::optimize_page_images_to_webp"
  else
    report[:status] = 'partial success'
    report[:changes_made] = changes.join(' ;; ')
    report[:error_message] = errors.join(' ;; ')
    report[:error_trace] = "page_tools.rb::optimize_page_images_to_webp"
  end

  report
end


############
# Portal assets
############

class AttachmentIDNotProvided < StandardError; end
def generate_attachment_download_url(attachment_id)

  if attachment_id.blank? || attachment_id.nil?
    raise AttachmentIDNotProvided, "Attachment ID not provided"
  end

  return "https://philosophie.ch/attachment/#{attachment_id}/download"
end


VALID_ASSET_TYPES = ['audio', 'video', 'pdf']
class InvalidAssetType < StandardError; end
class InvalidPage < StandardError; end
# deprecated
def get_media_blocks_download_urls(page, asset_type)

  unless VALID_ASSET_TYPES.include?(asset_type)
    raise InvalidAssetType, "Invalid asset type: '#{asset_type}'. Expected one of: #{VALID_ASSET_TYPES.map { |at| "'#{at}'" }.join(', ')}"
  end

  unless page
    raise InvalidPage, "Page not found"
  end

  block_name = "#{asset_type}_block"

  blocks = page&.elements&.filter { |element| element.name == block_name }

  files = blocks&.flat_map do |block|
    essences_with_attachment = block.contents&.filter { |content| content.essence.respond_to?(:attachment) }.map(&:essence)

    essences_with_attachment&.map do |essence|
      essence.attachment&.id ? generate_attachment_download_url(essence.attachment.id) : nil
    end

  end

  return files&.compact&.blank? ? "" : files.compact.join(', ')
end


VALID_ELEMENT_NAMES = ['picture_block', 'text_and_picture']
class InvalidElementName < StandardError; end
# deprecated
def get_picture_blocks_show_links(page, element_name)

  unless page
    raise InvalidPage, "Page not found"
  end

  unless VALID_ELEMENT_NAMES.include?(element_name)
    raise InvalidElementName, "Invalid element name: '#{element_name}'. Expected one of: #{VALID_ELEMENT_NAMES.map { |en| "'#{en}'" }.join(', ')}"
  end

  elements = page&.elements&.filter { |element| element.name == element_name }

  files = elements&.flat_map do |element|
    element.contents&.map do |content|
      essence = content.essence
      essence.respond_to?(:picture) ? generate_picture_show_url(essence.picture&.image_file&.url) : nil
    end
  end

  return files&.compact&.blank? ? "" : files.compact.join(', ')

end



#deprecated
def get_audio_blocks_file_names(page)
  audio_blocks = page&.elements&.filter { |element| element.name == 'audio_block' }

  audio_files = audio_blocks&.flat_map do |audio_block|
    audio_block.contents&.map do |content|
      essence = content.essence
      essence.respond_to?(:attachment) ? essence.attachment&.file_name : nil
    end
  end

  return audio_files&.compact&.blank? ? "" : audio_files.compact.join(', ')
end

#deprecated
def get_video_blocks_file_names(page)
  video_blocks = page&.elements&.filter { |element| element.name == 'video_block' }

  video_files = video_blocks&.flat_map do |video_block|
    video_block.contents&.map do |content|
      essence = content.essence
      essence.respond_to?(:attachment) ? essence.attachment&.file_name : nil
    end
  end

  return video_files&.compact&.blank? ? "" : video_files.compact.join(', ')
end

#deprecated
def get_pdf_blocks_file_names(page)
  pdf_blocks = page&.elements&.filter { |element| element.name == 'pdf_block' }

  pdf_files = pdf_blocks&.flat_map do |pdf_block|
    pdf_block.contents&.map do |content|
      essence = content.essence
      essence.respond_to?(:attachment) ? essence.attachment&.file_name : nil
    end
  end

  return pdf_files&.compact&.blank? ? "" : pdf_files.compact.join(', ')
end


#deprecated
def get_picture_blocks_file_names(page)
  picture_block_elements = page&.elements&.filter { |element| element.name == 'picture_block' }

  picture_files = picture_block_elements&.flat_map do |picture_block|
    picture_block.contents&.map do |content|
      essence = content.essence
      essence.respond_to?(:picture) ? essence.picture&.image_file_name : nil
    end
  end

  return picture_files&.compact&.blank? ? "" : picture_files.compact.join(', ')
end

#deprecated
def get_text_and_picture_blocks_file_names(page)
  text_and_picture_block_elements = page&.elements&.filter { |element| element.name == 'text_and_picture' }

  text_and_picture_files = text_and_picture_block_elements&.flat_map do |text_and_picture_block|
    text_and_picture_block.contents&.map do |content|
      essence = content.essence
      essence.respond_to?(:picture) ? essence.picture&.image_file_name : nil
    end
  end

  return text_and_picture_files&.compact&.blank? ? "" : text_and_picture_files.compact.join(', ')
end


############
# Other functions
############

def get_assigned_authors(page)
  page_is_article = page.page_layout == "article" ? true : false
  page_is_event = page.page_layout == "event" ? true : false
  page_is_info = page.page_layout == "info" ? true : false
  page_is_note = page.page_layout == "note" ? true : false

  unless page_is_article || page_is_event || page_is_info || page_is_note
    return ""
  end

  # Use new AlchemyPageAuthor system for all page types
  page.authors.map(&:slug).join(', ')
end


def update_assigned_authors(page, authors_str)

  Rails.logger.info("Updating assigned authors...")
  page_is_article = page.page_layout == "article" ? true : false
  page_is_event = page.page_layout == "event" ? true : false
  page_is_info = page.page_layout == "info" ? true : false
  page_is_note = page.page_layout == "note" ? true : false

  unless page_is_article || page_is_event || page_is_info || page_is_note
    Rails.logger.debug("\tPage is not an article or event or info or note. Skipping...")
    return {
      status: 'success',
      error_message: '',
      error_trace: '',
    }
  end

  result = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }

  begin
    Rails.logger.debug("\tPage is an article or event or info or note. Proceeding...")

    author_list = authors_str.to_s.split(',').map(&:strip).reject(&:blank?)
    profiles = []

    flag = true
    user_error_message = "Users not found or missing profiles: "
    for author in author_list
      user = Alchemy::User.find_by(login: author)

      if user.nil?
        user_error_message += "'#{author}', "
        flag = false
      elsif user.profile.nil?
        user_error_message += "'#{author}' (no profile), "
        flag = false
      else
        profiles << user.profile
      end
    end

    if !flag
      Rails.logger.error("\t#{user_error_message}")
      result[:status] = 'error'
      user_error_message = user_error_message[0..-3] unless user_error_message.nil? || user_error_message.empty?
      result[:error_message] = user_error_message unless user_error_message.nil? || user_error_message.empty?
      result[:error_trace] = "pages_tasks.rb::update_assigned_authors"
      return result
    end

    # Use new AlchemyPageAuthor system for all page types
    unique_profiles = profiles.uniq.compact
    page.authors = unique_profiles
    page.save!

    # New join rows get position 0: store the sheet order (0-based, as the portal does)
    page_authors = page.page_authors.reload
    unique_profiles.each_with_index do |profile, index|
      page_author = page_authors.find { |pa| pa.profile_id == profile.id }
      page_author.update_column(:position, index) if page_author && page_author.position != index
    end
    page.authors.reset

    Rails.logger.debug("\tAssigned authors updated successfully")
    result[:status] = 'success'
    return result

  rescue => e
    Rails.logger.error("\tError while updating assigned authors: #{e.message}")
    result[:status] = 'unhandled error'
    result[:error_message] = "#{e.class} :: #{e.message}"
    result[:error_trace] = e.backtrace.join(" ::: ")
    return result
  end
end


def has_html_header_tags(page)
  has_html_header_tags = false

  page.elements.each do |element|

    case element.name
    when 'intro', 'text_block', 'text_and_picture', 'note_intro'
      richtext_contents = element.contents.where(name: ['pre_headline', 'lead_text', 'text'])
      richtext_contents.each do |content|
        essence = content.essence

        body = essence.body? ? essence.body : ""

        # Regex to match any header tag from h1 to h6, even if multi-line
        has_html_header_tags = body.match?(/<h[1-6][^>]*>.*?<\/h[1-6]>/m)

        if has_html_header_tags
          return "yes"
        end
      end

    when 'aside_column'
      # This one has nested elements
      element.elements.each do |nested_element|
        nested_element.contents.each do |content|
          essence = content.essence

          body = essence.body? ? essence.body : ""

          # Regex to match any header tag from h1 to h6, even if multi-line
          has_html_header_tags = body.match?(/<h[1-6][^>]*>.*?<\/h[1-6]>/m)

          if has_html_header_tags
            return "yes"
          end
        end
      end
    end
  end

  return has_html_header_tags ? "yes" : ""

end

class TopicWithoutKeyError < StandardError; end
class TopicNotFoundError < StandardError; end

def topic_keys_by_interest_type(topics, interest_type)
  selected = topics.filter { |topic| topic.interest_type == interest_type }
  selected.each do |topic|
    raise TopicWithoutKeyError, "Topic #{topic.id} ('#{topic.name || topic.name_en}') has no key." if topic.key.blank?
  end

  return selected.map(&:key).join(", ")
end

def get_topics(page)

  topics_hashmap = {
    discipline: "",
    focus: "",
    badge: "",
    structural: "",
  }

  if page.page_layout == ''
    return topics_hashmap
  end

  intro_element = forced_intro_element(page)
  if intro_element
    topic_content = intro_element.contents.find { |content| content.name == 'topics' }
    topics = topic_content&.essence&.topics&.uniq || []

    topics_hashmap[:discipline] = topic_keys_by_interest_type(topics, "discipline")
    topics_hashmap[:focus] = topic_keys_by_interest_type(topics, "focus")
    topics_hashmap[:badge] = topic_keys_by_interest_type(topics, "badge")
    topics_hashmap[:structural] = topic_keys_by_interest_type(topics, "structural")
  end

  return topics_hashmap

end

def get_topic_by_key(key)
  # a blank key allows us to effectively remove the topic in the set function
  if key.blank?
    return nil
  end

  found = Topic.find_by(key: key.strip)

  # if we do pass a key however, we expect to find the topic
  if found.nil?
    raise TopicNotFoundError, "Topic with key '#{key}' not found."
  end

  return found
end

def set_topics(page, topic_keys)
  report = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }

  begin

    if page.page_layout == '' || page.page_layout == 'index'
      report[:status] = 'success'
      return report
    end

    intro_element = forced_intro_element(page)
    if intro_element.nil?
      # Page layout has no intro element (e.g. course) — nothing to set, skip gracefully
      report[:status] = 'success'
      return report
    end

    topic_content = intro_element.contents.find { |content| content.name == 'topics' }
    topics = topic_keys.map { |key| get_topic_by_key(key) }.compact.uniq
    update_response = topic_content.essence.update(topics: topics)

    if !update_response
      report[:status] = 'error'
      report[:error_message] = "Unknown error while updating topics, 'update' method returned `false`. Check logs for more details."
      report[:error_trace] = "pages_tools.rb::set_topics"
    else
      report[:status] = 'success'
    end

  rescue => e
    report[:status] = 'error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")

  ensure
    return report
  end

end


# Utils
def retrieve_page_slug(page)
  Alchemy::Engine.routes.url_helpers.show_page_path({
    locale: !page.language.default ? page.language_code : nil, urlname: page.urlname
  })
end


def get_created_at(page)
  page.created_at.strftime('%Y-%m-%d')
end

def parse_created_at(date)
  Date.parse(date.to_s)
end

def get_references_bib_keys(page)
  references = page.elements.named(:references).first
  unless references and page.page_layout == "article"
    Rails.logger.debug("get_references_bib_keys: No references element found")
    return ""
  end

  bibkeys = references.ingredient(:bibkeys)

  Rails.logger.debug("get_references_bib_keys: Found bibkeys = '#{bibkeys}'")

  return bibkeys.to_s.strip
end


def set_references_bib_keys(page, bibkeys)
  result = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }
  begin
    references = page.elements.named(:references).first

    unless references
      # Don't create a references element if there's nothing to set
      if bibkeys.to_s.strip.empty?
        result[:status] = 'success'
        return result
      end

      Rails.logger.warn("References element not found. Creating...")
      # Create the references element
      page.elements.create!(name: "references", page_id: page.id, parent_element_id: nil, public: true)
      page.reload
      references = page.elements.named(:references).first

      unless references
        raise "References element could not be created"
      end
    end

    # Update the bibkeys content using the proper Alchemy API
    bibkeys_content = references.content_by_name(:bibkeys)
    bibkeys_content.update_essence(ingredient: bibkeys)

    result[:status] = 'success'
    return result

  rescue => e
    result[:status] = 'unhandled error'
    result[:error_message] = "#{e.class} :: #{e.message}"
    result[:error_trace] = e.backtrace.join(" ::: ")
    return result
  end
end


def get_all_attachments_with_pages()
  return Alchemy::Attachment.all.filter { |attachment| attachment.pages != [] }
end


def get_attachment_links_portal(page, all_attachments_with_pages)
  result = []

  # 1. Look in the Richtext essences
  attachment_links_portal = page.elements.flat_map do |element|
    element.contents.flat_map do |content|
      next [] unless content.essence.is_a?(Alchemy::EssenceRichtext) && content.essence.body

      content.essence.body.scan(/href="([^"]*attachment[^"]*)"/).flatten
    end
  end

  attachment_links_portal.each do |link|
    # Remove everything from the link except the number after 'attachment/'
    # This is the attachment ID
    # Example: href="/attachment/1234/show" -> 1234
    # Example 2: href="/attachment/1234/download" -> 1234
    id = link.match(/\/attachment\/(\d+)\//)&.captures&.first

    attachment = Alchemy::Attachment.find_by(id: id)

    unless attachment
      result << "Attachment with ID '#{id}' in link '#{link}' not found"
      next
    end

    # Generate downloadable link instead of filename
    result << generate_attachment_download_url(id)
  end

  # 2. Look in the Embed elements of the page
  html_embed_elements = page.elements.flat_map do |element|
    element.contents.flat_map do |content|
      next [] unless content.essence.is_a?(Alchemy::EssenceHtml) && content.essence.source

      content.essence.source.scan(/src="([^"]*attachment[^"]*)"/).flatten
    end
  end

  html_embed_elements.each do |link|
    # Remove everything from the link except the number after 'attachment/'
    # This is the attachment ID
    # Example: src="/attachment/1234/show" -> 1234
    # Example 2: src="/attachment/1234/download" -> 1234
    id = link.match(/\/attachment\/(\d+)\//)&.captures&.first

    attachment = Alchemy::Attachment.find_by(id: id)

    unless attachment
      result << "Attachment with ID '#{id}' in link '#{link}' not found"
      next
    end

    # Generate downloadable link instead of filename
    result << generate_attachment_download_url(id)
  end

  # 3. Look for all attachments, and return those whose 'pages' include the current page
  page_attachments = all_attachments_with_pages.filter { |attachment| attachment.pages.map(&:id).include?(page.id) }.map { |attachment| generate_attachment_download_url(attachment.id) }

  result << page_attachments


  return result.flatten.reject { |element| element.nil? || element.strip.empty? }.uniq.join(", ")

end


def get_pre_headline(page)
  intro_element = forced_intro_element(page)
  return "" if intro_element.nil?
  intro_element.content_by_name(:pre_headline)&.essence&.body || ""
end


def set_pre_headline(page, pre_headline)
  intro_element = forced_intro_element(page)
  return if intro_element.nil?
  intro_element.content_by_name(:pre_headline)&.essence&.update({body: pre_headline})
end


def get_lead_text(page)
  intro_element = forced_intro_element(page)
  return "" if intro_element.nil?
  intro_element.content_by_name(:lead_text)&.essence&.body || ""
end


def set_lead_text(page, lead_text)
  intro_element = forced_intro_element(page)
  return if intro_element.nil?
  intro_element.content_by_name(:lead_text)&.essence&.update({body: lead_text})
end


def get_embed_blocks(page)
  page.elements.map { |element| element if element.name == "embed" }.compact
end

# Number of 'legacy' nodes (old elements the new editor keeps as black boxes) in the page body document.
# Blank for a page without a page body (still rendered from Alchemy elements).
def count_legacy_blocks(page)
  document = page.page_body&.document
  return "" if document.nil?

  count_nodes_of_type = lambda do |node|
    case node
    when Hash then (node['type'] == 'legacy' ? 1 : 0) + node.values.sum { |value| count_nodes_of_type.call(value) }
    when Array then node.sum { |value| count_nodes_of_type.call(value) }
    else 0
    end
  end

  count_nodes_of_type.call(document).to_s
end


def has_embed_blocks(page)
  get_embed_blocks(page).any? ? "yes" : ""
end


def read_raw_html(filename)
  File.read(filename)
end


def dltc_set_embed_block(page, content)

  embed_blocks = get_embed_blocks(page)

  unless embed_blocks.blank? || embed_blocks.size == 0
    embed_blocks.each do |embed_block|
      embed_block.destroy!
    end
  end

  # WARNING! page reloads! any uncommited changes are flushed
  # Better to execute this function independently of the others
  page.reload

  page.elements.create(name: "embed")

  embed_block = get_embed_blocks(page).first

  embed_block.contents.first.essence.update({source: content})

  page.save!

end


def get_references_blocks(page)
  page.elements.map { |element| element if element.name == "references" }.compact
end

def set_references_block(page, references_url, further_references_url)
  # Same as with the embed block, we delete all references blocks and create a new one

  references_blocks = get_references_blocks(page)

  unless references_blocks.blank? || references_blocks.size == 0
    references_blocks.each do |references_block|
      references_block.destroy!
    end
  end

  # WARNING! page reloads! any uncommited changes are flushed
  # Better to execute this function independently of the others
  page.reload

  page.elements.create(name: "references")

  references_block = get_references_blocks(page).first

  references_block.content_by_name("references_asset_url").essence.update!({body: references_url})

  references_block.content_by_name("further_references_asset_url").essence.update!({body: further_references_url})

  page.save!

end

def get_references_urls(page)
  urls = {
    references_url: "",
    further_references_url: ""
  }
  references_blocks = get_references_blocks(page)

  unless references_blocks.blank? || references_blocks.size == 0
    references_block = references_blocks.first
    references_url = references_block.content_by_name("references_asset_url")&.essence&.link
    further_references_url = references_block.content_by_name("further_references_asset_url")&.essence&.link

    urls[:references_url] = references_url.blank? ? "" : references_url
    urls[:further_references_url] = further_references_url.blank? ? "" : further_references_url
  end

  return urls

end

def soft_get_aside_columns(page)
  aside_columns = Alchemy::Element.where(parent_element_id: nil, page_id: page.id, name: "aside_column")

  return aside_columns
end

class MoreThanOneAsideColumnError < StandardError; end

def get_aside_column(page)
  aside_columns = Alchemy::Element.where(parent_element_id: nil, page_id: page.id, name: "aside_column")

  amount = aside_columns.length
  if amount > 1
    raise MoreThanOneAsideColumnError, "There are more than one aside column for page '#{page.id}'. Please clean this up and try again."
  end

  return aside_columns.first
end

def has_aside_column_content(page)
  aside_columns = Alchemy::Element.where(parent_element_id: nil, page_id: page.id, name: "aside_column", public: true)

  aside_columns.each do |aside_column|
    aside_column.nested_elements.where(public: true).each do |nested_element|
      nested_element.contents.each do |content|
        body = content.respond_to?(:body) ? content.body : content.ingredient
        return "TRUE" unless body.blank?
      end
    end
  end

  return "FALSE"
end

def get_article_metadata_element(aside_column)
  # This is a nested element inside the aside_column element
  if aside_column.blank?
    return nil
  else
    article_metadata = aside_column.nested_elements.filter { |nested_element| nested_element.name == "article_metadata" }.first
    if article_metadata.blank?
      return nil
    else
      return article_metadata
    end
  end
end


def set_article_metadata(page, how_to_cite, pure_html_asset_full_url, pure_pdf_asset_full_url)
  # pure_html_asset_full_url and pure_pdf_asset_full_url are meant to be full URLs
  # how_to_cite is EssenceRichtext

  report = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }

  begin
    aside_column = get_aside_column(page)

    if aside_column.blank?
      # create it
      page.elements.create!(name: "aside_column", page_id: page.id, parent_element_id: nil, public: true)
      aside_column = get_aside_column(page)

      if aside_column.blank?
        raise "Aside column could not be created"
      end

    end

    try_article_metadata = get_article_metadata_element(aside_column)

    if try_article_metadata.blank?
      # create it
      aside_column.nested_elements.create!(name: "article_metadata", page_id: page.id, parent_element_id: aside_column.id, public: true)
      aside_column.save!
    else
      # destroy it and create a new one
      try_article_metadata.destroy!
      aside_column.nested_elements.create!(name: "article_metadata", page_id: page.id, parent_element_id: aside_column.id, public: true)
      aside_column.save!
    end

    page.reload
    aside_column = get_aside_column(page)

    if aside_column.blank?
      raise "Aside column could not be created"
    end

    aside_column.update!(public: true)

    article_metadata = get_article_metadata_element(aside_column)

    if article_metadata.blank?
      raise "Article metadata could not be created"
    end

    article_metadata.update!(public: true)

    article_metadata.contents.find_by(name: "how_to_cite").essence.update!({body: how_to_cite})

    article_metadata.contents.find_by(name: "pure_html_url").essence.update!({body: pure_html_asset_full_url})

    article_metadata.contents.find_by(name: "pure_pdf_url").essence.update!({body: pure_pdf_asset_full_url})

    # Put the article metadata at the top of the aside column
    article_metadata.update!(position: 1)

    article_metadata.save!
    aside_column.nested_elements = aside_column.nested_elements.reorder('position ASC')
    aside_column.save!

    # Save everything
    page.save!

    report[:status] = 'success'

    return report

  rescue => e
    Rails.logger.error("Error while setting article metadata: #{e.message}")
    report[:status] = 'error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")

    return report
  end
end

def get_how_to_cite(article_metadata_element)
  article_metadata_element.contents.find_by(name: "how_to_cite").essence.body
end

def get_pure_html_asset(article_metadata_element, pure_links_base_url)
  full_url = article_metadata_element.contents.find_by(name: "pure_html_url").essence.body
  return  full_url&.start_with?(pure_links_base_url) ? full_url.gsub(pure_links_base_url, "") : full_url
end

def get_pure_pdf_asset(article_metadata_element, pure_links_base_url)
  full_url = article_metadata_element.contents.find_by(name: "pure_pdf_url").essence.body
  return  full_url&.start_with?(pure_links_base_url) ? full_url.gsub(pure_links_base_url, "") : full_url
end

# how_to_cite is read-only: old article_metadata element value if any, else ''
def get_page_how_to_cite(page)
  return '' unless page.page_layout == "article"
  article_metadata_element = get_article_metadata_element(get_aside_column(page))
  article_metadata_element.nil? ? '' : get_how_to_cite(article_metadata_element).to_s
rescue MoreThanOneAsideColumnError
  ''  # deprecated column: a messy aside column must not fail the row
end

# PURE links are read-only page columns (pure_html_url, pure_pdf_url): show them without the base URL
def get_pure_asset_from_column(full_url, pure_links_base_url)
  full_url = full_url.to_s
  full_url.start_with?(pure_links_base_url) ? full_url.delete_prefix(pure_links_base_url) : full_url
end

def get_metadata_json(article_metadata_element)
  metadata_content = article_metadata_element.contents.find_by(name: "metadata")
  return metadata_content.present? ? metadata_content.essence.body.to_s : ''
end


def get_academic_metadata_json(page)
  academic_metadata = page.elements.named(:academic_metadata).first
  unless academic_metadata and page.page_layout == "article"
    Rails.logger.debug("get_academic_metadata_json: No academic_metadata element found")
    return ""
  end

  metadata_json = academic_metadata.ingredient(:metadata_json)
  return metadata_json.to_s.strip
end


def set_academic_metadata_json(page, metadata_json_str)
  result = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }
  begin
    # Find or create academic_metadata element
    academic_metadata = page.elements.named(:academic_metadata).first

    unless academic_metadata
      Rails.logger.warn("Academic metadata element not found. Creating...")
      # Create the academic_metadata element
      page.elements.create!(name: "academic_metadata", page_id: page.id, parent_element_id: nil, public: true)
      page.reload
      academic_metadata = page.elements.named(:academic_metadata).first

      unless academic_metadata
        raise "Academic metadata element could not be created"
      end
    end

    # Update the metadata_json content using the proper Alchemy API
    metadata_json_content = academic_metadata.content_by_name(:metadata_json)
    metadata_json_content.update_essence(ingredient: metadata_json_str)

    result[:status] = 'success'
    return result

  rescue => e
    result[:status] = 'unhandled error'
    result[:error_message] = "#{e.class} :: #{e.message}"
    result[:error_trace] = e.backtrace.join(" ::: ")
    return result
  end
end


def unpublish_page(page)
  report = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }

  begin
    page.update(public_on: nil, public_until: nil, published_at: nil)
    page.save!
    report[:status] = 'success'
    return report

  rescue => e
    report[:status] = 'error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    return report
  end

end


def get_published(page)
  if not page.public_on
    return "UNPUBLISHED"
  else
    return "PUBLISHED"
  end
end

def get_hidden(page)
  page.hidden? ? "TRUE" : "FALSE"
end

def get_creator(page)
  creator_id = page.creator_id
  creator = Alchemy::User.find_by(id: creator_id)
  return creator.blank? ? "" : creator.login
end

# Login of the web user who last saved the page, 'system' for a save without one, or a script's label
def get_last_updater(page)
  return page.updater_key.to_s
end

def get_last_updated_date(page)
  # In YYYY-MM-DD format
  return page.updated_at.strftime('%Y-%m-%d')
end


def generate_asset_filename(page, media_name, extension)
  sanitized_urlname = page.urlname.gsub('/', '-')
  filename = "#{sanitized_urlname}-#{media_name}#{n}.#{extension}"
  return filename
end


# Comments
def get_comments(page)
  Comment.find_comments_for_commentable('Alchemy::Page', page.id).distinct.order('created_at DESC')
end

def get_latest_comment_login_and_date(page)
  latest_comment = get_comments(page).first

  login = Alchemy::User.find_by(id: latest_comment&.user_id)&.login
  date = latest_comment.blank? ? "" : latest_comment.created_at.strftime('%Y-%m-%d')

  return {login: login, date: date}
end


# Threads (via ReplyConnection join table)
def get_reply_target_id(page)
  conn = ReplyConnection.from_page(page.id).first
  return '' if conn.nil?
  conn.target_page_id || conn.target_publication_id || ''
end

def get_reply_target_type(page)
  conn = ReplyConnection.from_page(page.id).first
  return '' if conn.nil?
  return 'page' if conn.target_page_id.present?
  return 'publication' if conn.target_publication_id.present?
  ''
end

def set_reply_target(page, target_id_s, target_type)
  begin
    existing = ReplyConnection.from_page(page.id).first

    if target_id_s.blank?
      existing&.destroy
      return ""
    end

    target_id = target_id_s.to_i

    if target_type == 'publication'
      target = Publication.find_by(id: target_id)
      if target.blank?
        return "Publication with ID '#{target_id}' not found for reply target"
      end
      if existing
        existing.update!(target_page_id: nil, target_publication_id: target.id)
      else
        ReplyConnection.create!(source_page_id: page.id, target_publication_id: target.id)
      end
    else
      target = Alchemy::Page.find_by(id: target_id)
      if target.blank?
        return "Page with ID '#{target_id}' not found for reply target"
      end
      if existing
        existing.update!(target_page_id: target.id, target_publication_id: nil)
      else
        ReplyConnection.create!(source_page_id: page.id, target_page_id: target.id)
      end
    end

    return ""
  rescue => e
    return "Could not set reply target. Details :: #{e.class} :: #{e.message}"
  end
end

def get_replied_by(page)
  connections = ReplyConnection.targeting_page(page.id)
  entries = connections.map do |conn|
    if conn.source_page_id.present?
      source_page = Alchemy::Page.find_by(id: conn.source_page_id)
      { slug: source_page&.urlname || '', type: 'page' }
    elsif conn.source_publication_id.present?
      source_pub = Publication.find_by(id: conn.source_publication_id)
      { slug: source_pub&.publication_key || '', type: 'publication' }
    end
  end.compact
  entries.empty? ? '' : entries.to_json
end



# Anonymous pages

def get_anon(page)

  anon_value = page.anonymous

  if anon_value.nil?
    return ""
  end

  return anon_value.to_s.strip.upcase
end


def set_anon(page, raw_value)

  page_layout = page.page_layout

  case page_layout

  when 'note'
    if raw_value.nil? || raw_value == ""
      raise ArgumentError, "'anon' value must be a string that represents a boolean, or a boolean itself. Got no value"
    end

    value_s = raw_value.to_s.strip.downcase
    value = value_s == "true" ? true : false

    if value != true && value != false
      raise ArgumentError, "'anon' value must be a string that represents a boolean, or a boolean itself. Got: [[ #{raw_value} ]]"
    end

    intro_element = forced_intro_element(page)
    return if intro_element.nil?
    intro_element.content_by_name(:anonymous)&.essence&.update!({value: value})

  end

end




def get_side_column_block_keys(page)
  page.side_column_blocks.order('alchemy_page_side_column_blocks.position').pluck(:key).join(', ')
end

def set_side_column_block_keys(page, keys_str)
  result = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }
  begin
    key_list = keys_str.to_s.split(',').map(&:strip).reject(&:blank?)

    if key_list.empty?
      page.side_column_block_ids = []
      result[:status] = 'success'
      return result
    end

    blocks = key_list.map do |key|
      block = SideColumnBlock.find_by(key: key)
      unless block
        result[:status] = 'error'
        result[:error_message] = "SideColumnBlock with key '#{key}' not found"
        result[:error_trace] = "page_tools.rb::set_side_column_block_keys"
        return result
      end
      block
    end

    page.side_column_block_ids = blocks.map(&:id)
    result[:status] = 'success'
    return result

  rescue => e
    result[:status] = 'unhandled error'
    result[:error_message] = "#{e.class} :: #{e.message}"
    result[:error_trace] = e.backtrace.join(" ::: ")
    return result
  end
end


def ad_hoc_error(subreport)
  subreport[:status] = 'error'
  subreport[:error_message] = 'AD HOC not implemented'
end


############
# Dialectica-specific content generation
############

def generate_dltc_issue_toc(page)
  report = {
    status: 'not started',
    changes_made: '',
    error_message: '',
    error_trace: '',
  }

  begin
    academic_metadata_el = page.elements.named(:academic_metadata).first
    raise "No academic_metadata element on page #{page.id}" unless academic_metadata_el

    metadata_json_str = academic_metadata_el.content_by_name(:metadata_json)&.essence&.body
    raise "No metadata_json content in academic_metadata element" unless metadata_json_str.present?

    metadata = JSON.parse(metadata_json_str)
    raise "Not a journal_issue page (type=#{metadata["type"]})" unless metadata["type"] == "journal_issue"

    volume    = metadata["volume"]
    issue_num = metadata["issue"]
    raise "Missing volume or issue in metadata" unless volume.present? && issue_num.present?

    articles = Publication
      .where(pub_type: "dltc", published: true)
      .where("academic_metadata @> ?", { type: "article", volume: volume, issue: issue_num }.to_json)
      .includes(publication_authors: { profile: :user })
      .order(Arel.sql("CAST(NULLIF(regexp_replace(academic_metadata->>'pages', '[^0-9].*', '', 'g'), '') AS integer) ASC NULLS LAST"))

    if articles.empty?
      report[:status] = 'success'
      report[:changes_made] = "No published articles found for vol #{volume} issue #{issue_num}. Nothing generated."
      return report
    end

    html = %Q(<ul class="dltc-publication-page__issue-articles">\n)
    articles.each do |pub|
      pub_path = pub.url_prefix.present? ? "/#{pub.url_prefix}/#{pub.publication_key}" : "/#{pub.publication_key}"
      title = CGI.escapeHTML(pub.title.presence || pub.name.presence || pub.publication_key)

      author_parts = pub.publication_authors.sort_by(&:position).map do |pa|
        profile      = pa.profile
        user         = profile&.user
        profile_slug = profile&.slug
        profile_link = profile_slug.present? ? "/profil/#{profile_slug}" : nil

        if user&.lastname.present?
          firstname_str = user.firstname.present? ? "#{CGI.escapeHTML(user.firstname)} " : ""
          lastname_html = profile_link \
            ? %Q(<a href="#{profile_link}" target="_blank" rel="noopener">#{CGI.escapeHTML(user.lastname)}</a>) \
            : CGI.escapeHTML(user.lastname)
          "#{firstname_str}#{lastname_html}"
        elsif user&.firstname.present?
          profile_link \
            ? %Q(<a href="#{profile_link}" target="_blank" rel="noopener">#{CGI.escapeHTML(user.firstname)}</a>) \
            : CGI.escapeHTML(user.firstname)
        elsif profile&.name.present?
          profile_link \
            ? %Q(<a href="#{profile_link}" target="_blank" rel="noopener">#{CGI.escapeHTML(profile.name)}</a>) \
            : CGI.escapeHTML(profile.name)
        elsif profile_slug.present?
          %Q(<a href="#{profile_link}" target="_blank" rel="noopener">#{CGI.escapeHTML(profile_slug)}</a>)
        end
      end.compact.reject(&:blank?)

      html += "<li>\n"
      html += "  <div>#{author_parts.join(", ")}</div>\n" if author_parts.present?
      html += %Q(  <div class="dltc-publication-page__issue-article-detail"><a href="#{pub_path}" target="_blank" rel="noopener">#{title}</a></div>\n)
      html += "</li>\n"
    end
    html += "</ul>"

    aside_column = get_aside_column(page)
    if aside_column.blank?
      page.elements.create!(name: "aside_column", page_id: page.id, parent_element_id: nil, public: true)
      aside_column = get_aside_column(page)
      raise "Aside column could not be created" if aside_column.blank?
    end
    aside_column.update!(public: true)

    # Idempotency: remove existing TOC pair (title_block at pos 1 containing "Table of Contents").
    existing_toc_title = aside_column.nested_elements.find do |e|
      e.name == "title_block" && e.position == 1 &&
        e.contents.find_by(name: "text")&.essence&.body&.include?("Table of Contents")
    end
    if existing_toc_title
      existing_toc_text = aside_column.nested_elements.find { |e| e.name == "text_block" && e.position == 2 }
      existing_toc_text&.destroy!
      existing_toc_title.destroy!
      aside_column.reload
    end

    toc_title = aside_column.nested_elements.create!(
      name: "title_block", page_id: page.id, parent_element_id: aside_column.id, public: true
    )
    toc_title.contents.find_by(name: "text").essence.update!(body: "Table of Contents")
    toc_title.update!(position: 1)

    toc_text = aside_column.nested_elements.create!(
      name: "text_block", page_id: page.id, parent_element_id: aside_column.id, public: true
    )
    toc_text.contents.find_by(name: "text").essence.update!(body: html)
    toc_text.update!(position: 2)

    aside_column.reload
    aside_column.nested_elements = aside_column.nested_elements.reorder("position ASC")
    aside_column.save!
    page.reload

    report[:status] = 'success'
    report[:changes_made] = "Generated TOC: #{articles.size} articles for vol #{volume} issue #{issue_num}"
    report

  rescue => e
    report[:status] = 'error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    report
  end
end


def create_pdf_block(page)
  report = {
    status: 'not started',
    error_message: '',
    error_trace: '',
  }

  begin
    # Validate input
    if page.nil? || page.blank?
      raise InvalidPage, "Page is required and cannot be nil"
    end

    # Create the pdf_block element
    pdf_block = page.elements.create!(name: "pdf_block")

    # Create the pdf_asset_url content with empty essence
    new_essence_text = Alchemy::EssenceText.create!(body: "")
    pdf_block.contents.create!(
      name: "pdf_asset_url",
      essence: new_essence_text
    )

    # Save
    pdf_block.save!
    page.save!

    # Return success
    report[:status] = 'success'
    return report

  rescue InvalidPage => e
    report[:status] = 'error'
    report[:error_message] = e.message
    report[:error_trace] = "page_tools.rb::create_pdf_block::validation"
    return report

  rescue => e
    report[:status] = 'unhandled error'
    report[:error_message] = "#{e.class} :: #{e.message}"
    report[:error_trace] = e.backtrace.join(" ::: ")
    return report
  end
end


############
# REPORT ROW (same columns, in the same order, as the pages.rb report)
# Used by export_pages.rb and swap_webp_asset_urls.rb, so the two cannot drift from each other.
############

PAGE_REPORT_COLUMNS = %i[
  _to_do _sort id published hidden name
  pre_headline title lead_text embedded_html_base_name content_languages translation_group
  breadcrumb_key language_code urlname link _request bibkey
  how_to_cite pure_html_asset pure_pdf_asset doi _has_doi side_column_blocks created_at
  presented_entity_type presentation_of page_layout created_by last_updated_by last_updated_date
  replies_to reply_to_type replied_by tag_page_type tag_media tag_content_type
  tag_language tag_institution tag_canton tag_project tag_public tag_references
  tag_footnotes ref_bib_keys _ref_people references_asset_url _further_refs further_references_asset_url
  _depends_on _link _abstract assigned_authors anon intro_image_asset
  _intro_image_caption audio_assets video_assets pdf_assets picture_assets text_and_picture_assets embed_blocks
  _attachment_links_assets attachment_links_portal legacy_blocks_num has_html_header_tags topics_discipline topics_focus topics_badge
  topics_structural aside_column_content status changes_made error_message error_trace
  original_order result_order
].freeze

# A row with every column blank (or the given values). Raises on a column that is not in the layout.
def blank_page_report_row(values = {})
  unknown = values.keys - PAGE_REPORT_COLUMNS
  raise ArgumentError, "Unknown page report column(s): #{unknown.join(', ')}" unless unknown.empty?

  PAGE_REPORT_COLUMNS.to_h { |column| [column, ''] }.merge(values)
end

# The database-derived columns of a page. The status is 'success' or 'partial success' (intro problems).
def build_page_report_row(page, all_attachments_with_pages, result_order)
  # Track if page has intro-related issues
  partial_success = false
  partial_error_messages = []

  # Determine if this page layout should have an intro element
  # Based on page_tools.rb patterns: article, event, info, note have intros
  # Also: call_for_papers, job, topic, standard (based on intro element names and metadata usage)
  layouts_with_intro = ['article', 'event', 'info', 'note', 'call_for_papers', 'job', 'topic', 'standard']
  should_have_intro = layouts_with_intro.include?(page.page_layout)

  # Build the report row with the same structure as pages.rb
  tags_to_cols = tag_array_to_columns(page.tag_names)
  retrieved_slug = retrieve_page_slug(page)

  # Get intro-dependent fields with error handling
  begin
    pre_headline = get_pre_headline(page)
  rescue => e
    pre_headline = ""
    if should_have_intro
      partial_success = true
      partial_error_messages << "pre_headline: #{e.message}"
      Rails.logger.warn("Page #{page.id} (#{page.page_layout}): Could not get pre_headline - #{e.message}")
    end
  end

  begin
    lead_text = get_lead_text(page)
  rescue => e
    lead_text = ""
    if should_have_intro
      partial_success = true
      partial_error_messages << "lead_text: #{e.message}"
      Rails.logger.warn("Page #{page.id} (#{page.page_layout}): Could not get lead_text - #{e.message}")
    end
  end

  begin
    topics_hashmap = get_topics(page)
  rescue => e
    topics_hashmap = {discipline: "", focus: "", badge: "", structural: ""}
    if should_have_intro
      partial_success = true
      partial_error_messages << "topics: #{e.message}"
      Rails.logger.warn("Page #{page.id} (#{page.page_layout}): Could not get topics - #{e.message}")
    end
  end

  begin
    assigned_authors = get_assigned_authors(page)
  rescue => e
    assigned_authors = ""
    if should_have_intro
      partial_success = true
      partial_error_messages << "assigned_authors: #{e.message}"
      Rails.logger.warn("Page #{page.id} (#{page.page_layout}): Could not get assigned_authors - #{e.message}")
    end
  end

  begin
    intro_image_asset = get_asset_names(page, "intro", ELEMENT_NAME_AND_URL_FIELD_MAP[:"intro"])
  rescue => e
    intro_image_asset = ""
    if should_have_intro
      partial_success = true
      partial_error_messages << "intro_image_asset: #{e.message}"
      Rails.logger.warn("Page #{page.id} (#{page.page_layout}): Could not get intro_image_asset - #{e.message}")
    end
  end

  # Get references info
  references_base_url = "https://assets.philosophie.ch/references/articles/"
  all_references_urls = get_references_urls(page)
  references_asset_url = all_references_urls[:references_url] ? all_references_urls[:references_url].gsub(references_base_url, '') : ''
  further_references_asset_url = all_references_urls[:further_references_url] ? all_references_urls[:further_references_url].gsub(references_base_url, '') : ''

  # Article metadata (read-only)
  pure_links_base_url = "https://assets.philosophie.ch/dialectica/"
  how_to_cite = get_page_how_to_cite(page)
  pure_html_asset = get_pure_asset_from_column(page.pure_html_url, pure_links_base_url)
  pure_pdf_asset = get_pure_asset_from_column(page.pure_pdf_url, pure_links_base_url)

  # Get side column blocks (all page layouts)
  side_column_blocks = get_side_column_block_keys(page)

  # Get published status once to avoid inconsistency
  published_status = get_published(page)

  # Generate appropriate link based on published status
  page_link = if published_status == "PUBLISHED"
    "https://www.philosophie.ch#{retrieved_slug}"
  else
    "https://www.philosophie.ch/admin/pages/#{page.id}/edit"
  end

  blank_page_report_row(
    id: page.id,
    published: published_status,
    hidden: get_hidden(page),
    name: page.name,
    pre_headline: pre_headline,
    title: page.title,
    lead_text: lead_text,
    content_languages: page.page_languages.pluck(:language_code).sort.join(', '),
    translation_group: page.page_translation_group_key || '',
    breadcrumb_key: page.breadcrumb_key || '',
    language_code: page.language_code,
    urlname: page.urlname,
    link: page_link,
    bibkey: page.bibkey || '',
    how_to_cite: how_to_cite,
    pure_html_asset: pure_html_asset,
    pure_pdf_asset: pure_pdf_asset,
    doi: page.doi || '',
    side_column_blocks: side_column_blocks,
    created_at: get_created_at(page),
    presented_entity_type: page.presented_entity_type || '',
    presentation_of: page.presented_entity_identifier || '',
    page_layout: page.page_layout,
    created_by: get_creator(page),
    last_updated_by: get_last_updater(page),
    last_updated_date: get_last_updated_date(page),
    replies_to: get_reply_target_id(page),
    reply_to_type: get_reply_target_type(page),
    replied_by: get_replied_by(page),

    tag_page_type: tags_to_cols[:tag_page_type],
    tag_media: tags_to_cols[:tag_media],
    tag_content_type: tags_to_cols[:tag_content_type],
    tag_language: tags_to_cols[:tag_language],
    tag_institution: tags_to_cols[:tag_institution],
    tag_canton: tags_to_cols[:tag_canton],
    tag_public: tags_to_cols[:tag_public],
    tag_project: tags_to_cols[:tag_project],
    tag_references: tags_to_cols[:tag_references],
    tag_footnotes: tags_to_cols[:tag_footnotes],

    ref_bib_keys: get_references_bib_keys(page),
    references_asset_url: references_asset_url,
    further_references_asset_url: further_references_asset_url,

    assigned_authors: assigned_authors,
    anon: get_anon(page),

    intro_image_asset: intro_image_asset,
    **get_media_columns(page),

    embed_blocks: has_embed_blocks(page),
    attachment_links_portal: get_attachment_links_portal(page, all_attachments_with_pages),
    legacy_blocks_num: count_legacy_blocks(page),
    has_html_header_tags: has_html_header_tags(page),

    topics_discipline: topics_hashmap[:discipline],
    topics_focus: topics_hashmap[:focus],
    topics_badge: topics_hashmap[:badge],
    topics_structural: topics_hashmap[:structural],

    aside_column_content: has_aside_column_content(page),
    status: partial_success ? 'partial success' : 'success',
    error_message: partial_error_messages.join(' | '),
    result_order: result_order,
  )
end

# Row for a page ID that does not exist. The caller sets status and error_message.
def build_empty_page_row(result_order)
  blank_page_report_row(result_order: result_order)
end

# Row for a page that raised. The caller sets status, error_message and error_trace.
def build_error_page_row(page, result_order)
  blank_page_report_row(
    id: page&.id || '',
    name: page&.name || '',
    title: page&.title || '',
    language_code: page&.language_code || '',
    urlname: page&.urlname || '',
    page_layout: page&.page_layout || '',
    result_order: result_order,
  )
end
