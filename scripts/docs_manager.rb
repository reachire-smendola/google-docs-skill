#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '_bootstrap'

require 'google/apis/docs_v1'
require 'google/apis/drive_v3'
require 'google/apis/sheets_v4'
require 'google/apis/calendar_v3'
require 'google/apis/people_v1'
require 'googleauth'
require 'googleauth/stores/file_token_store'
require 'fileutils'
require 'json'
require 'webrick'
require 'socket'
require 'ansi/code'

# Google Docs Manager - Google CLI Integration for Document Operations
# Version: 1.0.0
# Scopes: Docs, Drive, Calendar, Contacts, Gmail
class DocsManager
  # OAuth scopes - ALL Google skills share these
  DOCS_SCOPE = Google::Apis::DocsV1::AUTH_DOCUMENTS
  DRIVE_SCOPE = Google::Apis::DriveV3::AUTH_DRIVE
  SHEETS_SCOPE = Google::Apis::SheetsV4::AUTH_SPREADSHEETS
  CALENDAR_SCOPE = Google::Apis::CalendarV3::AUTH_CALENDAR
  CONTACTS_SCOPE = Google::Apis::PeopleV1::AUTH_CONTACTS
  GMAIL_SCOPE = 'https://www.googleapis.com/auth/gmail.modify'

  CONFIG_DIR = ENV['GOOGLE_SKILL_CONFIG_DIR'] || File.join(Dir.home, '.google-docs-skill')
  FileUtils.mkdir_p(CONFIG_DIR)
  CREDENTIALS_PATH = File.join(CONFIG_DIR, 'client_secret.json')
  TOKEN_PATH = File.join(CONFIG_DIR, 'token.json')

  HIGHLIGHT_COLORS = {
    'yellow' => { red: 1.0, green: 0.95, blue: 0.45 },
    'blue' => { red: 0.75, green: 0.88, blue: 1.0 },
    'green' => { red: 0.78, green: 0.93, blue: 0.78 },
    'pink' => { red: 1.0, green: 0.82, blue: 0.88 },
    'gray' => { red: 0.88, green: 0.88, blue: 0.88 }
  }.freeze

  TEXT_COLORS = {
    'blue' => { red: 0.1, green: 0.33, blue: 0.75 },
    'green' => { red: 0.12, green: 0.5, blue: 0.2 },
    'red' => { red: 0.8, green: 0.1, blue: 0.1 },
    'orange' => { red: 0.9, green: 0.45, blue: 0.05 },
    'gray' => { red: 0.35, green: 0.35, blue: 0.35 }
  }.freeze

  # Exit codes
  EXIT_SUCCESS = 0
  EXIT_OPERATION_FAILED = 1
  EXIT_AUTH_ERROR = 2
  EXIT_API_ERROR = 3
  EXIT_INVALID_ARGS = 4

  def initialize
    @docs_service = Google::Apis::DocsV1::DocsService.new
    @docs_service.client_options.application_name = 'Google Docs Skill'
    @docs_service.authorization = authorize

    @drive_service = Google::Apis::DriveV3::DriveService.new
    @drive_service.client_options.application_name = 'Google Docs Skill'
    @drive_service.authorization = authorize
  end

  # Authorize using shared OAuth token with all scopes
  def authorize
    client_id = Google::Auth::ClientId.from_file(CREDENTIALS_PATH)
    token_store = Google::Auth::Stores::FileTokenStore.new(file: TOKEN_PATH)

    # Include ALL scopes for shared token
    authorizer = Google::Auth::UserAuthorizer.new(
      client_id,
      [DRIVE_SCOPE, SHEETS_SCOPE, DOCS_SCOPE, CALENDAR_SCOPE, CONTACTS_SCOPE, GMAIL_SCOPE],
      token_store
    )

    user_id = 'default'
    credentials = authorizer.get_credentials(user_id)

    if credentials.nil?
      run_auth_flow(authorizer)
      credentials = authorizer.get_credentials(user_id)
    end

    # Auto-refresh expired tokens
    credentials.refresh! if credentials.expired?
    credentials
  end

  def find_free_port(start: 3000)
    (start..start + 20).each do |port|
      TCPServer.new('127.0.0.1', port).close
      return port
    rescue Errno::EADDRINUSE
      next
    end
    raise 'No free port found in range 3000..3020'
  end

  # Run OAuth flow using localhost redirect (replaces deprecated OOB flow).
  # Opens a temporary WEBrick server to catch the callback, then stores the token.
  def run_auth_flow(authorizer)
    port        = find_free_port
    redirect    = "http://localhost:#{port}"
    url         = authorizer.get_authorization_url(base_url: redirect)
    auth_code   = nil

    server = WEBrick::HTTPServer.new(
      Port: port,
      Logger: WEBrick::Log.new('/dev/null'),
      AccessLog: []
    )

    server.mount_proc '/' do |req, res|
      if req.query['code']
        auth_code = req.query['code']
        res['Content-Type'] = 'text/html'
        res.body = '<html><body><h2>Authorization successful!</h2><p>You can close this window.</p></body></html>'
        Thread.new { sleep 1; server.shutdown }
      else
        res.body = '<html><body><p>Waiting for authorization...</p></body></html>'
      end
    end

    Thread.new { server.start }

    $stderr.puts "\nOpen this URL to authorize:\n\n  #{ANSI.blue { ANSI.underline { url } }}\n\n"
    $stderr.flush

    timeout = 180
    start   = Time.now
    sleep 0.5 until auth_code || (Time.now - start) > timeout
    server.shutdown rescue nil

    if auth_code.nil?
      output_json({ status: 'error', error_code: 'AUTH_TIMEOUT', message: 'Timed out waiting for authorization' })
      exit EXIT_AUTH_ERROR
    end

    authorizer.get_and_store_credentials_from_code(
      user_id: 'default',
      code: auth_code,
      base_url: redirect
    )

    output_json({
      status: 'success',
      message: 'Authorization complete. Token stored successfully.',
      token_path: TOKEN_PATH
    })

    puts "\nAuthorization successful — you can now use all Google Docs skill commands."
  rescue StandardError => e
    output_json({ status: 'error', error_code: 'AUTH_FAILED', message: "Authorization failed: #{e.message}" })
    exit EXIT_AUTH_ERROR
  end

  SUGGEST_COMMANDS = %w[suggest-insert suggest-append suggest-delete suggest-replace].freeze

  def suggest(command, input)
    raise ArgumentError, 'Expected a JSON object' unless input.is_a?(Hash)

    document_id = input.fetch(:document_id)
    raise ArgumentError, 'Invalid document_id' unless document_id.is_a?(String) && !document_id.strip.empty?

    requests = suggestion_requests(command, input)
    control = { writeMode: 'SUGGEST' }
    control[:requiredRevisionId] = input[:revision_id] if input[:revision_id]

    # The bundled client would discard writeMode (defaulting to a direct edit)
    # and commentUpdateState. Keep both sides of this request as raw JSON.
    response = @docs_service.batch_update_document(
      document_id,
      JSON.generate(requests: requests, writeControl: control),
      options: { skip_serialization: true, skip_deserialization: true }
    )
    result = JSON.parse(response)
    state = result['commentUpdateState']
    unless state == 'ALL_SAVED'
      output_json(status: 'error', operation: command, document_id: document_id,
                  error_code: 'SUGGESTION_UNCONFIRMED', comment_update_state: state,
                  message: 'Save not confirmed. Inspect the document before retrying; changes may have been committed.')
      exit EXIT_OPERATION_FAILED
    end

    output_json(status: 'success', operation: command, document_id: document_id,
                revision_id: result.dig('writeControl', 'requiredRevisionId'), comment_update_state: state)
  rescue KeyError, ArgumentError => e
    output_json(status: 'error', error_code: 'INVALID_ARGUMENTS', message: e.message)
    exit EXIT_INVALID_ARGS
  rescue Google::Apis::Error => e
    output_json(status: 'error', operation: command, error_code: 'API_ERROR', message: e.message)
    exit EXIT_API_ERROR
  end

  def suggestion_requests(command, input)
    raise ArgumentError, 'Unknown suggestion command' unless SUGGEST_COMMANDS.include?(command)

    requests = []
    if %w[suggest-delete suggest-replace].include?(command)
      index = input.fetch(:start_index)
      finish = input.fetch(:end_index)
      unless index.is_a?(Integer) && index.positive? && finish.is_a?(Integer) && finish > index
        raise ArgumentError, 'Expected 1 <= start_index < end_index'
      end
      requests << { deleteContentRange: { range: { startIndex: index, endIndex: finish } } }
      return requests if command == 'suggest-delete'
    end

    text = input.fetch(:text)
    raise ArgumentError, 'Expected nonempty text' unless text.is_a?(String) && !text.empty?

    if command == 'suggest-append'
      requests << { insertText: { endOfSegmentLocation: {}, text: text } }
    else
      index = input.fetch(:index) if command == 'suggest-insert'
      raise ArgumentError, 'Expected a positive index' unless index.is_a?(Integer) && index.positive?

      requests << { insertText: { location: { index: index }, text: text } }
    end
    requests
  end
  private :suggestion_requests

  # Read document content
  def read_document(document_id:)
    document = @docs_service.get_document(document_id)

    # Extract text content
    content = extract_text_content(document.body.content)

    output_json({
      status: 'success',
      operation: 'read',
      document_id: document.document_id,
      title: document.title,
      content: content,
      revision_id: document.revision_id
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'read',
      message: "Google Docs API error: #{e.message}",
      details: e.body
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'READ_FAILED',
      operation: 'read',
      message: "Failed to read document: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Read document content AND download all inline images to persistent files for vision analysis
  def read_with_images(document_id:)
    require 'net/http'
    require 'uri'

    document = @docs_service.get_document(document_id)
    content = extract_text_content(document.body.content)

    image_files = []
    if document.inline_objects
      document.inline_objects.each do |object_id, inline_obj|
        props = inline_obj&.inline_object_properties&.embedded_object
        next unless props

        content_uri = props.image_properties&.content_uri || props.image_properties&.source_uri
        next unless content_uri

        credentials = @docs_service.authorization
        credentials.refresh! if credentials.expired?
        access_token = credentials.access_token

        uri = URI.parse(content_uri)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = true
        request = Net::HTTP::Get.new(uri.request_uri)
        request['Authorization'] = "Bearer #{access_token}"
        response = http.request(request)

        next unless response.is_a?(Net::HTTPSuccess)

        ext = case response['content-type']
              when /png/ then '.png'
              when /gif/ then '.gif'
              when /webp/ then '.webp'
              else '.jpg'
              end

        img_dir = File.join(CONFIG_DIR, 'doc_images')
        FileUtils.mkdir_p(img_dir)
        img_path = File.join(img_dir, "#{document_id}_#{object_id}#{ext}")
        File.binwrite(img_path, response.body)

        # Find position in document body so images can be placed in context
        position = nil
        document.body.content.each do |element|
          next unless element.paragraph
          element.paragraph.elements&.each do |pe|
            if pe.inline_object_element&.inline_object_id == object_id
              position = pe.start_index
            end
          end
        end

        image_files << {
          object_id: object_id,
          path: img_path,
          content_type: response['content-type'],
          title: props.title,
          description: props.description,
          position: position
        }
      rescue StandardError => e
        image_files << { object_id: object_id, error: e.message }
      end
    end

    output_json({
      status: 'success',
      operation: 'read_with_images',
      document_id: document.document_id,
      title: document.title,
      content: content,
      revision_id: document.revision_id,
      images: image_files
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'read_with_images',
      message: "Google Docs API error: #{e.message}",
      details: e.body
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'READ_FAILED',
      operation: 'read_with_images',
      message: "Failed to read document: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Get document structure (headings, sections)
  def get_structure(document_id:)
    document = @docs_service.get_document(document_id)

    structure = []
    document.body.content.each do |element|
      next unless element.paragraph

      paragraph = element.paragraph
      next unless paragraph.paragraph_style && paragraph.paragraph_style.named_style_type

      style = paragraph.paragraph_style.named_style_type
      if style.start_with?('HEADING_')
        level = style.split('_').last.to_i
        text = extract_paragraph_text(paragraph)
        structure << {
          level: level,
          text: text,
          start_index: element.start_index,
          end_index: element.end_index
        }
      end
    end

    output_json({
      status: 'success',
      operation: 'structure',
      document_id: document.document_id,
      title: document.title,
      structure: structure
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'structure',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'STRUCTURE_FAILED',
      operation: 'structure',
      message: "Failed to get document structure: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Read ordinary body paragraph ranges for annotation.
  def read_ranges(document_id:)
    document = @docs_service.get_document(document_id, suggestions_view_mode: 'SUGGESTIONS_INLINE')

    paragraphs = document.body.content.filter_map do |element|
      next unless element.paragraph

      text = extract_paragraph_text(element.paragraph)
      next if text.strip.empty?

      paragraph_data = {
        start_index: element.start_index,
        end_index: element.end_index,
        text: text
      }

      style = element.paragraph.paragraph_style&.named_style_type
      paragraph_data[:named_style_type] = style if style
      paragraph_data
    end

    output_json({
      status: 'success',
      operation: 'read-ranges',
      document_id: document.document_id,
      revision_id: document.revision_id,
      title: document.title,
      paragraphs: paragraphs,
      tables_included: false
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'read-ranges',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'READ_RANGES_FAILED',
      operation: 'read-ranges',
      message: "Failed to read paragraph ranges: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Insert text at specific index
  def insert_text(document_id:, text:, index: 1)
    requests = [
      {
        insert_text: {
          location: { index: index },
          text: text
        }
      }
    ]

    result = @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
    )

    output_json({
      status: 'success',
      operation: 'insert',
      document_id: document_id,
      inserted_at: index,
      text_length: text.length,
      revision_id: result.document_id
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'insert',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'INSERT_FAILED',
      operation: 'insert',
      message: "Failed to insert text: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Append text to end of document
  def append_text(document_id:, text:)
    document = @docs_service.get_document(document_id)
    end_index = document.body.content.last.end_index - 1

    requests = [
      {
        insert_text: {
          location: { index: end_index },
          text: text
        }
      }
    ]

    result = @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
    )

    output_json({
      status: 'success',
      operation: 'append',
      document_id: document_id,
      appended_at: end_index,
      text_length: text.length,
      revision_id: result.document_id
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'append',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'APPEND_FAILED',
      operation: 'append',
      message: "Failed to append text: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Replace text (find and replace)
  def replace_text(document_id:, find:, replace:, match_case: false)
    requests = [
      {
        replace_all_text: {
          contains_text: {
            text: find,
            match_case: match_case
          },
          replace_text: replace
        }
      }
    ]

    result = @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
    )

    replacements = result.replies.first.replace_all_text.occurrences_changed || 0

    output_json({
      status: 'success',
      operation: 'replace',
      document_id: document_id,
      find: find,
      replace: replace,
      occurrences: replacements
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'replace',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'REPLACE_FAILED',
      operation: 'replace',
      message: "Failed to replace text: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Format text (bold, italic, underline, highlight, color)
  def format_text(document_id:, start_index:, end_index:, bold: nil, italic: nil, underline: nil,
                  highlight: :missing, color: :missing)
    text_style = {}
    text_style[:bold] = bold unless bold.nil?
    text_style[:italic] = italic unless italic.nil?
    text_style[:underline] = underline unless underline.nil?

    unless highlight == :missing
      if highlight == false || highlight.nil?
        text_style[:background_color] = nil
      elsif highlight.is_a?(String)
        color = HIGHLIGHT_COLORS[highlight.downcase]
        unless color
          raise ArgumentError, "Unknown highlight color: #{highlight}. Valid colors: #{HIGHLIGHT_COLORS.keys.join(', ')}"
        end

        text_style[:background_color] = { color: { rgb_color: color } }
      else
        raise ArgumentError, 'highlight must be a color name, false, or null'
      end
    end

    unless color == :missing
      if color == false || color.nil?
        text_style[:foreground_color] = nil
      elsif color.is_a?(String)
        rgb_color = TEXT_COLORS[color.downcase]
        unless rgb_color
          raise ArgumentError, "Unknown text color: #{color}. Valid colors: #{TEXT_COLORS.keys.join(', ')}"
        end

        text_style[:foreground_color] = { color: { rgb_color: rgb_color } }
      else
        raise ArgumentError, 'color must be a color name, false, or null'
      end
    end

    requests = [
      {
        update_text_style: {
          range: {
            start_index: start_index,
            end_index: end_index
          },
          text_style: text_style,
          fields: text_style.keys.map { |key| text_style_field_name(key) }.join(',')
        }
      }
    ]

    result = @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
    )

    output_json({
      status: 'success',
      operation: 'format',
      document_id: document_id,
      range: { start: start_index, end: end_index },
      formatting: text_style
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'format',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'FORMAT_FAILED',
      operation: 'format',
      message: "Failed to format text: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Insert page break
  def insert_page_break(document_id:, index:)
    requests = [
      {
        insert_page_break: {
          location: { index: index }
        }
      }
    ]

    result = @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
    )

    output_json({
      status: 'success',
      operation: 'page_break',
      document_id: document_id,
      inserted_at: index
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'page_break',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'PAGE_BREAK_FAILED',
      operation: 'page_break',
      message: "Failed to insert page break: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Insert inline image from URL
  def insert_image(document_id:, image_url:, index: nil, width: nil, height: nil)
    # If no index provided, append to end
    if index.nil?
      document = @docs_service.get_document(document_id)
      index = document.body.content.last.end_index - 1
    end

    # Build the image properties
    object_size = {}
    object_size[:width] = { magnitude: width, unit: 'PT' } if width
    object_size[:height] = { magnitude: height, unit: 'PT' } if height

    insert_request = {
      insert_inline_image: {
        location: { index: index },
        uri: image_url
      }
    }

    # Add size if specified
    unless object_size.empty?
      insert_request[:insert_inline_image][:object_size] = object_size
    end

    requests = [insert_request]

    result = @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
    )

    output_json({
      status: 'success',
      operation: 'insert_image',
      document_id: document_id,
      inserted_at: index,
      image_url: image_url,
      revision_id: result.document_id
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'insert_image',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'INSERT_IMAGE_FAILED',
      operation: 'insert_image',
      message: "Failed to insert image: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Create new document
  def create_document(title:, content: nil)
    document = Google::Apis::DocsV1::Document.new(title: title)
    result = @docs_service.create_document(document)

    # Add initial content if provided
    if content
      requests = [
        {
          insert_text: {
            location: { index: 1 },
            text: content
          }
        }
      ]
      @docs_service.batch_update_document(
        result.document_id,
        Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
      )
    end

    output_json({
      status: 'success',
      operation: 'create',
      document_id: result.document_id,
      title: result.title,
      revision_id: result.revision_id
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'create',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'CREATE_FAILED',
      operation: 'create',
      message: "Failed to create document: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Delete content from document (clear range)
  def delete_content(document_id:, start_index:, end_index:)
    requests = [
      {
        delete_content_range: {
          range: {
            start_index: start_index,
            end_index: end_index
          }
        }
      }
    ]

    result = @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
    )

    output_json({
      status: 'success',
      operation: 'delete',
      document_id: document_id,
      deleted_range: { start: start_index, end: end_index }
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'delete',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'DELETE_FAILED',
      operation: 'delete',
      message: "Failed to delete content: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Insert a table into a document
  def insert_table(document_id:, rows:, cols:, index: nil, data: nil)
    # Get document to find insertion point if not specified
    if index.nil?
      document = @docs_service.get_document(document_id)
      index = document.body.content.last.end_index - 1
    end

    # Create the table
    insert_requests = [
      {
        insert_table: {
          rows: rows,
          columns: cols,
          location: { index: index }
        }
      }
    ]

    @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: insert_requests)
    )

    # If data provided, populate the table cells
    if data && data.length > 0
      # Re-read document to get table structure
      document = @docs_service.get_document(document_id)

      # Find the table we just inserted (it should be near our index)
      table_element = nil
      document.body.content.each do |element|
        if element.table && element.start_index >= index
          table_element = element
          break
        end
      end

      if table_element
        # Populate cells in reverse order to preserve indices
        cell_requests = []
        data.reverse.each_with_index do |row_data, rev_row_idx|
          row_idx = data.length - 1 - rev_row_idx
          next if row_idx >= rows

          row_data.reverse.each_with_index do |cell_content, rev_col_idx|
            col_idx = row_data.length - 1 - rev_col_idx
            next if col_idx >= cols

            # Get the cell's content index
            table_row = table_element.table.table_rows[row_idx]
            next unless table_row

            table_cell = table_row.table_cells[col_idx]
            next unless table_cell

            # Cell content starts after the cell's structural element
            cell_start = table_cell.content.first.start_index

            cell_requests << {
              insert_text: {
                location: { index: cell_start },
                text: cell_content.to_s
              }
            }
          end
        end

        unless cell_requests.empty?
          @docs_service.batch_update_document(
            document_id,
            Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: cell_requests)
          )
        end
      end
    end

    output_json({
      status: 'success',
      operation: 'insert_table',
      document_id: document_id,
      rows: rows,
      columns: cols,
      inserted_at: index
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'insert_table',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'INSERT_TABLE_FAILED',
      operation: 'insert_table',
      message: "Failed to insert table: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Internal table insertion (no JSON output, for use within other methods)
  def insert_table_internal(document_id:, rows:, cols:, index:, data: nil)
    # Create the table
    insert_requests = [
      {
        insert_table: {
          rows: rows,
          columns: cols,
          location: { index: index }
        }
      }
    ]

    @docs_service.batch_update_document(
      document_id,
      Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: insert_requests)
    )

    # If data provided, populate the table cells
    return unless data && data.length > 0

    # Re-read document to get table structure
    document = @docs_service.get_document(document_id)

    # Docs adds a newline before the table. Never populate a later, unrelated table.
    table_element = document.body.content.find { |element| element.table && element.start_index == index + 1 }
    raise "Inserted table not found at index #{index + 1}" unless table_element

    # Populate cells in reverse order to preserve indices
    cell_requests = []
    data.reverse.each_with_index do |row_data, rev_row_idx|
      row_idx = data.length - 1 - rev_row_idx
      next if row_idx >= rows

      row_data.reverse.each_with_index do |cell_content, rev_col_idx|
        col_idx = row_data.length - 1 - rev_col_idx
        next if col_idx >= cols

        next if cell_content.empty?

        table_row = table_element.table.table_rows.fetch(row_idx)
        table_cell = table_row.table_cells.fetch(col_idx)
        cell_start = table_cell.content.first.start_index

        cell_requests << {
          insert_text: {
            location: { index: cell_start },
            text: cell_content.to_s
          }
        }
      end
    end

    unless cell_requests.empty?
      @docs_service.batch_update_document(
        document_id,
        Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: cell_requests)
      )
    end
  end

  # Create document from markdown with proper formatting
  def create_from_markdown(title:, markdown:)
    # Create document first
    document = Google::Apis::DocsV1::Document.new(title: title)
    result = @docs_service.create_document(document)
    document_id = result.document_id

    parsed = write_markdown(document_id, markdown, 1)

    output_json({
      status: 'success',
      operation: 'create_from_markdown',
      document_id: document_id,
      title: title,
      revision_id: result.revision_id,
      tables_inserted: parsed[:tables].length
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'create_from_markdown',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'CREATE_FAILED',
      operation: 'create_from_markdown',
      message: "Failed to create document: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  # Insert markdown with proper formatting into existing document
  def insert_from_markdown(document_id:, markdown:, index: nil)
    # If no index provided, append to end
    if index.nil?
      document = @docs_service.get_document(document_id)
      index = document.body.content.last.end_index - 1
    end

    parsed = write_markdown(document_id, markdown, index)

    output_json({
      status: 'success',
      operation: 'insert_from_markdown',
      document_id: document_id,
      inserted_at: index,
      text_length: parsed[:text].length,
      formats_applied: parsed[:formats].length,
      tables_inserted: parsed[:tables].length
    })
  rescue Google::Apis::Error => e
    output_json({
      status: 'error',
      error_code: 'API_ERROR',
      operation: 'insert_from_markdown',
      message: "Google Docs API error: #{e.message}"
    })
    exit EXIT_API_ERROR
  rescue StandardError => e
    output_json({
      status: 'error',
      error_code: 'INSERT_MARKDOWN_FAILED',
      operation: 'insert_from_markdown',
      message: "Failed to insert markdown: #{e.message}"
    })
    exit EXIT_OPERATION_FAILED
  end

  private

  def write_markdown(document_id, markdown, index)
    parsed = parse_markdown(markdown, index)
    requests = []
    unless parsed[:text].empty?
      requests << { insert_text: { location: { index: index }, text: parsed[:text] } }
    end
    requests.concat(parsed[:formats].reverse.filter_map { |fmt| build_format_request(fmt) })
    unless requests.empty?
      @docs_service.batch_update_document(
        document_id,
        Google::Apis::DocsV1::BatchUpdateDocumentRequest.new(requests: requests)
      )
    end

    # Creating and filling tables shifts everything after them.
    parsed[:tables].reverse_each do |table|
      insert_table_internal(
        document_id: document_id, rows: table[:num_rows], cols: table[:num_cols],
        index: table[:insert_index], data: table[:rows]
      )
    end
    parsed
  end

  # Docs positions (including table insertion points) count UTF-16 code units.
  def docs_length(text)
    text.encode('UTF-16LE').bytesize / 2
  end

  # Parse markdown and return plain text with formatting info
  def parse_markdown(markdown, current_index = 1)
    text = ''
    formats = []
    tables = []

    lines = markdown.lines
    i = 0
    while i < lines.length
      line = lines[i].rstrip

      if line.start_with?('# ')
        # H1 heading
        heading_text = line[2..] + "\n"
        formats << { type: :heading1, start: current_index, end: current_index + docs_length(heading_text) - 1 }
        text += heading_text
        current_index += docs_length(heading_text)
      elsif line.start_with?('## ')
        # H2 heading
        heading_text = line[3..] + "\n"
        formats << { type: :heading2, start: current_index, end: current_index + docs_length(heading_text) - 1 }
        text += heading_text
        current_index += docs_length(heading_text)
      elsif line.start_with?('### ')
        # H3 heading
        heading_text = line[4..] + "\n"
        formats << { type: :heading3, start: current_index, end: current_index + docs_length(heading_text) - 1 }
        text += heading_text
        current_index += docs_length(heading_text)
      elsif line.start_with?('- [ ] ') || line.start_with?('* [ ] ')
        # Unchecked checkbox item
        item_content = line[6..]
        bullet_prefix = '☐ '
        processed = process_inline_formatting(item_content, current_index + bullet_prefix.length, formats)
        item_text = bullet_prefix + processed[:text] + "\n"
        text += item_text
        current_index += docs_length(item_text)
      elsif line.start_with?('- [x] ') || line.start_with?('* [x] ') || line.start_with?('- [X] ') || line.start_with?('* [X] ')
        # Checked checkbox item
        item_content = line[6..]
        bullet_prefix = '☑ '
        processed = process_inline_formatting(item_content, current_index + bullet_prefix.length, formats)
        item_text = bullet_prefix + processed[:text] + "\n"
        text += item_text
        current_index += docs_length(item_text)
      elsif line.start_with?('- ') || line.start_with?('* ')
        # Bullet list item - also process inline formatting
        item_content = line[2..]
        bullet_prefix = '• '
        processed = process_inline_formatting(item_content, current_index + bullet_prefix.length, formats)
        item_text = bullet_prefix + processed[:text] + "\n"
        text += item_text
        current_index += docs_length(item_text)
      elsif line.match?(/^(\d+)\. (.*)$/)
        # Numbered list item - process inline formatting
        match = line.match(/^(\d+)\. (.*)$/)
        num_prefix = match[1] + '. '
        item_content = match[2]
        processed = process_inline_formatting(item_content, current_index + num_prefix.length, formats)
        item_text = num_prefix + processed[:text] + "\n"
        text += item_text
        current_index += docs_length(item_text)
      elsif line == '---'
        # Horizontal rule - use em dash line
        rule_text = "———————————————————————————\n"
        text += rule_text
        current_index += rule_text.length
      elsif line.start_with?('|') && line.end_with?('|')
        # Markdown table - collect all table rows
        table_rows = []
        while i < lines.length
          current_line = lines[i].rstrip
          break unless current_line.start_with?('|') && current_line.end_with?('|')

          # Parse cells from the line
          cells = current_line[1..-2].split('|', -1).map(&:strip)

          # Skip separator lines (|---|---|)
          unless cells.all? { |c| c.match?(/^[-:]+$/) }
            table_rows << cells
          end
          i += 1
        end
        i -= 1  # Back up one since the outer loop will increment

        # Store table with position info
        if table_rows.length > 0
          tables << {
            rows: table_rows,
            insert_index: current_index,
            num_rows: table_rows.length,
            num_cols: table_rows.map(&:length).max
          }
          # Add a placeholder newline for the table
          text += "\n"
          current_index += 1
        end
      elsif line.empty?
        # Empty line
        text += "\n"
        current_index += 1
      else
        # Regular paragraph - handle inline formatting
        processed = process_inline_formatting(line, current_index, formats)
        para_text = processed[:text] + "\n"
        text += para_text
        current_index += docs_length(para_text)
      end

      i += 1
    end

    { text: text, formats: formats, tables: tables }
  end

  # Process inline markdown formatting (**bold**, *italic*, `code`)
  def process_inline_formatting(line, base_index, formats)
    result_text = ''
    pos = 0
    current_offset = 0

    while pos < line.length
      if line[pos, 2] == '**'
        # Bold - find closing **
        end_pos = line.index('**', pos + 2)
        if end_pos
          bold_text = line[pos + 2...end_pos]
          start_idx = base_index + docs_length(result_text)
          result_text += bold_text
          formats << { type: :bold, start: start_idx, end: start_idx + docs_length(bold_text) }
          pos = end_pos + 2
        else
          result_text += line[pos]
          pos += 1
        end
      elsif line[pos] == '*' && line[pos, 2] != '**'
        # Italic - find closing *
        end_pos = line.index('*', pos + 1)
        if end_pos && line[end_pos, 2] != '**'
          italic_text = line[pos + 1...end_pos]
          start_idx = base_index + docs_length(result_text)
          result_text += italic_text
          formats << { type: :italic, start: start_idx, end: start_idx + docs_length(italic_text) }
          pos = end_pos + 1
        else
          result_text += line[pos]
          pos += 1
        end
      elsif line[pos] == '`'
        # Code - find closing `
        end_pos = line.index('`', pos + 1)
        if end_pos
          code_text = line[pos + 1...end_pos]
          start_idx = base_index + docs_length(result_text)
          result_text += code_text
          formats << { type: :code, start: start_idx, end: start_idx + docs_length(code_text) }
          pos = end_pos + 1
        else
          result_text += line[pos]
          pos += 1
        end
      else
        result_text += line[pos]
        pos += 1
      end
    end

    { text: result_text }
  end

  # Build a Google Docs format request from parsed format info
  def build_format_request(fmt)
    case fmt[:type]
    when :heading1
      {
        update_paragraph_style: {
          range: { start_index: fmt[:start], end_index: fmt[:end] },
          paragraph_style: { named_style_type: 'HEADING_1' },
          fields: 'namedStyleType'
        }
      }
    when :heading2
      {
        update_paragraph_style: {
          range: { start_index: fmt[:start], end_index: fmt[:end] },
          paragraph_style: { named_style_type: 'HEADING_2' },
          fields: 'namedStyleType'
        }
      }
    when :heading3
      {
        update_paragraph_style: {
          range: { start_index: fmt[:start], end_index: fmt[:end] },
          paragraph_style: { named_style_type: 'HEADING_3' },
          fields: 'namedStyleType'
        }
      }
    when :bold
      {
        update_text_style: {
          range: { start_index: fmt[:start], end_index: fmt[:end] },
          text_style: { bold: true },
          fields: 'bold'
        }
      }
    when :italic
      {
        update_text_style: {
          range: { start_index: fmt[:start], end_index: fmt[:end] },
          text_style: { italic: true },
          fields: 'italic'
        }
      }
    when :code
      {
        update_text_style: {
          range: { start_index: fmt[:start], end_index: fmt[:end] },
          text_style: {
            font_family: 'Courier New',
            background_color: {
              color: { rgb_color: { red: 0.95, green: 0.95, blue: 0.95 } }
            }
          },
          fields: 'fontFamily,backgroundColor'
        }
      }
    end
  end

  def text_style_field_name(key)
    case key
    when :background_color
      'backgroundColor'
    when :foreground_color
      'foregroundColor'
    else
      key.to_s
    end
  end

  # Extract text content from document body
  def extract_text_content(content_elements)
    text = []
    content_elements.each do |element|
      if element.paragraph
        text << extract_paragraph_text(element.paragraph)
      elsif element.table
        text << extract_table_text(element.table)
      end
    end
    text.join("\n")
  end

  # Extract text from paragraph
  def extract_paragraph_text(paragraph)
    return '' unless paragraph.elements

    paragraph.elements.map do |element|
      element.text_run&.content || ''
    end.join
  end

  # Extract text from table
  def extract_table_text(table)
    rows = []
    table.table_rows.each do |row|
      cells = row.table_cells.map do |cell|
        extract_text_content(cell.content)
      end
      rows << cells.join(' | ')
    end
    rows.join("\n")
  end

  # Output JSON to stdout
  def output_json(data)
    puts JSON.pretty_generate(data)
  end

  # Check if OAuth credentials are configured
  def self.credentials_configured?
    File.exist?(CREDENTIALS_PATH)
  end

  def self.output_json_static(data)
    puts JSON.pretty_generate(data)
  end

  # Auth error message when credentials are missing — tells agent/user to initiate OAuth setup
  def self.missing_credentials_error
    output_json_static({
      status: 'error',
      error_code: 'MISSING_CREDENTIALS',
      message: 'OAuth not configured. This skill requires Google OAuth credentials.',
      expected_path: CREDENTIALS_PATH,
      action_required: [
        'Step 1: Run ruby scripts/setup_auth.rb to create OAuth credentials',
        'Step 2: Run ruby scripts/docs_manager.rb auth to complete authorization'
      ]
    })
    exit EXIT_AUTH_ERROR
  end
end

# CLI Interface
def usage
  puts <<~USAGE
    Google Docs Manager - Document Operations CLI
    Version: 1.0.0

    Usage:
      #{File.basename($PROGRAM_NAME)} <command> [options]

    Commands:
      auth <code>              Complete OAuth authorization with code
      read <document_id>       Read document content
      read-ranges <document_id> Read paragraph text with start/end indices
      suggest-insert           Suggest text at index (JSON via stdin)
      suggest-append           Suggest text at the end (JSON via stdin)
      suggest-delete           Suggest removing [start_index, end_index) (JSON via stdin)
      suggest-replace          Suggest replacing [start_index, end_index) with text (JSON via stdin)
      structure <document_id>  Get document structure (headings)
      insert                   Insert text at specific index (JSON via stdin)
      append                   Append text to end of document (JSON via stdin)
      replace                  Find and replace text (JSON via stdin)
      format                   Format text (bold, italic, underline, highlight, color) (JSON via stdin)
      page-break               Insert page break (JSON via stdin)
      create                   Create new document (JSON via stdin)
      create-from-markdown     Create new document from markdown (JSON via stdin)
      insert-from-markdown     Insert formatted markdown into existing doc (JSON via stdin)
      delete                   Delete content range (JSON via stdin)
      insert-image             Insert inline image from URL (JSON via stdin)
      insert-table             Insert table with optional data (JSON via stdin)

    JSON Input Formats:

      Insert:
        {
          "document_id": "abc123",
          "text": "Text to insert",
          "index": 1                    # Optional, default 1
        }

      Append:
        {
          "document_id": "abc123",
          "text": "Text to append"
        }

      Replace:
        {
          "document_id": "abc123",
          "find": "old text",
          "replace": "new text",
          "match_case": false           # Optional, default false
        }

      Format:
        {
          "document_id": "abc123",
          "start_index": 1,
          "end_index": 10,
          "bold": true,                 # Optional
          "italic": true,               # Optional
          "underline": true,            # Optional
          "highlight": "yellow",        # Optional: yellow, blue, green, pink, gray, or false/null to clear
          "color": "blue"               # Optional: blue, green, red, orange, gray, or false/null to clear
        }

      Page Break:
        {
          "document_id": "abc123",
          "index": 100
        }

      Create:
        {
          "title": "New Document",
          "content": "Initial content" # Optional
        }

      Delete:
        {
          "document_id": "abc123",
          "start_index": 1,
          "end_index": 10
        }

    Examples:
      # Complete OAuth authorization
      #{File.basename($PROGRAM_NAME)} auth YOUR_AUTH_CODE

      # Read document
      #{File.basename($PROGRAM_NAME)} read 1abc-xyz-123

      # Read paragraph ranges
      #{File.basename($PROGRAM_NAME)} read-ranges 1abc-xyz-123

      # Get document structure
      #{File.basename($PROGRAM_NAME)} structure 1abc-xyz-123

      # Insert text
      echo '{"document_id":"abc123","text":"Hello World","index":1}' | #{File.basename($PROGRAM_NAME)} insert

      # Append text
      echo '{"document_id":"abc123","text":"\\n\\nAppended text"}' | #{File.basename($PROGRAM_NAME)} append

      # Replace text
      echo '{"document_id":"abc123","find":"old","replace":"new"}' | #{File.basename($PROGRAM_NAME)} replace

      # Format text
      echo '{"document_id":"abc123","start_index":1,"end_index":10,"bold":true}' | #{File.basename($PROGRAM_NAME)} format

      # Highlight text
      echo '{"document_id":"abc123","start_index":1,"end_index":10,"highlight":"yellow"}' | #{File.basename($PROGRAM_NAME)} format

      # Color text
      echo '{"document_id":"abc123","start_index":1,"end_index":10,"color":"blue"}' | #{File.basename($PROGRAM_NAME)} format

      # Clear text color
      echo '{"document_id":"abc123","start_index":1,"end_index":10,"color":null}' | #{File.basename($PROGRAM_NAME)} format

      # Clear highlight
      echo '{"document_id":"abc123","start_index":1,"end_index":10,"highlight":false}' | #{File.basename($PROGRAM_NAME)} format

      # Create new document
      echo '{"title":"My Document","content":"Hello World"}' | #{File.basename($PROGRAM_NAME)} create

    Exit Codes:
      0 - Success
      1 - Operation failed
      2 - Authentication error
      3 - API error
      4 - Invalid arguments
  USAGE
end

# Main execution
if __FILE__ == $PROGRAM_NAME
  if ARGV.empty?
    usage
    exit DocsManager::EXIT_INVALID_ARGS
  end

  command = ARGV[0]

  # Handle auth command separately (doesn't require initialized service)
  if command == 'auth'
    DocsManager.missing_credentials_error unless DocsManager.credentials_configured?
    temp_manager = DocsManager.allocate
    client_id    = Google::Auth::ClientId.from_file(DocsManager::CREDENTIALS_PATH)
    token_store  = Google::Auth::Stores::FileTokenStore.new(file: DocsManager::TOKEN_PATH)
    authorizer   = Google::Auth::UserAuthorizer.new(
      client_id,
      [DocsManager::DRIVE_SCOPE, DocsManager::SHEETS_SCOPE, DocsManager::DOCS_SCOPE,
       DocsManager::CALENDAR_SCOPE, DocsManager::CONTACTS_SCOPE, DocsManager::GMAIL_SCOPE],
      token_store
    )
    temp_manager.run_auth_flow(authorizer)
    exit DocsManager::EXIT_SUCCESS
  end

  # All other commands require OAuth credentials
  unless DocsManager.credentials_configured?
    DocsManager.missing_credentials_error
  end

  # Create manager (which requires authorization)
  manager = DocsManager.new

  case command

  when *DocsManager::SUGGEST_COMMANDS
    begin
      input = JSON.parse(STDIN.read, symbolize_names: true)
    rescue JSON::ParserError => e
      DocsManager.output_json_static(status: 'error', error_code: 'INVALID_JSON', message: e.message)
      exit DocsManager::EXIT_INVALID_ARGS
    end
    manager.suggest(command, input)

  when 'read'
    if ARGV.length < 2
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_DOCUMENT_ID',
        message: 'Document ID required'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.read_document(document_id: ARGV[1])

  when 'read-ranges'
    if ARGV.length < 2
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_DOCUMENT_ID',
        message: 'Document ID required'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.read_ranges(document_id: ARGV[1])

  when 'structure'
    if ARGV.length < 2
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_DOCUMENT_ID',
        message: 'Document ID required'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.get_structure(document_id: ARGV[1])

  when 'read-with-images'
    if ARGV.length < 2
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_DOCUMENT_ID',
        message: 'Document ID required'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.read_with_images(document_id: ARGV[1])

  when 'insert'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:text]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, text'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.insert_text(
      document_id: input[:document_id],
      text: input[:text],
      index: input[:index] || 1
    )

  when 'append'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:text]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, text'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.append_text(
      document_id: input[:document_id],
      text: input[:text]
    )

  when 'replace'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:find] && input[:replace]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, find, replace'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.replace_text(
      document_id: input[:document_id],
      find: input[:find],
      replace: input[:replace],
      match_case: input[:match_case] || false
    )

  when 'format'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:start_index] && input[:end_index]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, start_index, end_index'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.format_text(
      document_id: input[:document_id],
      start_index: input[:start_index],
      end_index: input[:end_index],
      bold: input[:bold],
      italic: input[:italic],
      underline: input[:underline],
      highlight: input.key?(:highlight) ? input[:highlight] : :missing,
      color: input.key?(:color) ? input[:color] : :missing
    )

  when 'page-break'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:index]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, index'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.insert_page_break(
      document_id: input[:document_id],
      index: input[:index]
    )

  when 'create'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:title]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required field: title'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.create_document(
      title: input[:title],
      content: input[:content]
    )

  when 'create-from-markdown'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:title] && input[:markdown]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: title, markdown'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.create_from_markdown(
      title: input[:title],
      markdown: input[:markdown]
    )

  when 'insert-from-markdown'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:markdown]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, markdown'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.insert_from_markdown(
      document_id: input[:document_id],
      markdown: input[:markdown],
      index: input[:index]
    )

  when 'delete'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:start_index] && input[:end_index]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, start_index, end_index'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.delete_content(
      document_id: input[:document_id],
      start_index: input[:start_index],
      end_index: input[:end_index]
    )

  when 'insert-image'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:image_url]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, image_url'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.insert_image(
      document_id: input[:document_id],
      image_url: input[:image_url],
      index: input[:index],
      width: input[:width],
      height: input[:height]
    )

  when 'insert-table'
    input = JSON.parse(STDIN.read, symbolize_names: true)

    unless input[:document_id] && input[:rows] && input[:cols]
      puts JSON.pretty_generate({
        status: 'error',
        error_code: 'MISSING_REQUIRED_FIELDS',
        message: 'Required fields: document_id, rows, cols'
      })
      exit DocsManager::EXIT_INVALID_ARGS
    end

    manager.insert_table(
      document_id: input[:document_id],
      rows: input[:rows],
      cols: input[:cols],
      index: input[:index],
      data: input[:data]
    )

  else
    puts JSON.pretty_generate({
      status: 'error',
      error_code: 'INVALID_COMMAND',
      message: "Unknown command: #{command}",
      valid_commands: ['auth', 'read', 'read-ranges', 'read-with-images', 'structure', *DocsManager::SUGGEST_COMMANDS,
                       'insert', 'append', 'replace', 'format', 'page-break', 'create', 'create-from-markdown',
                       'insert-from-markdown', 'delete', 'insert-image', 'insert-table']
    })
    usage
    exit DocsManager::EXIT_INVALID_ARGS
  end

  exit DocsManager::EXIT_SUCCESS
end
