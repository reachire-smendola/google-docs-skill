# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../scripts/drive_manager'
require_relative '../scripts/docs_manager'

class SharingTest < Minitest::Test
  def test_invalid_recipients_never_reach_drive
    [
      %w[--role writer],
      %w[--emial person@example.org --role writer],
      %w[--email --role writer],
      %w[--type anyone --email person@example.org],
      %w[--type user --type anyone],
      %w[--type domain],
      %w[--type anyone --domain example.org]
    ].each do |args|
      assert_raises(ArgumentError) { parse_share_args(%w[--file-id doc] + args) }
    end
    assert_raises(ArgumentError) { DriveManager.allocate.share(file_id: 'doc', role: 'writer') }
  end

  def test_public_access_requires_explicit_anyone
    service = Object.new
    def service.create_permission(_file_id, permission, fields:)
      permission
    end

    def service.get_file(_file_id, fields:)
      Google::Apis::DriveV3::File.new
    end

    manager = DriveManager.allocate
    manager.instance_variable_set(:@drive_service, service)
    {
      %w[--email person@example.org] => ['user', 'person@example.org', nil],
      %w[--type domain --domain example.org] => ['domain', nil, 'example.org'],
      %w[--type anyone] => ['anyone', nil, nil]
    }.each do |args, expected|
      out, = capture_io { manager.share(**parse_share_args(%w[--file-id doc] + args)) }
      assert_equal expected, JSON.parse(out).fetch('permission').values_at('type', 'email', 'domain')
    end
  end
end

class DocumentTest < Minitest::Test
  def setup
    @service = Object.new
    @manager = DocsManager.allocate
    @manager.instance_variable_set(:@docs_service, @service)
  end

  def test_embedded_download_only_requests_google_content_without_headers
    http = Object.new
    requests = []
    http.define_singleton_method(:get_response) do |*args|
      requests << args
      Net::HTTPOK.new('1.1', '200', 'OK')
    end
    fetch = ->(url) { @manager.send(:fetch_embedded_image, url, http: http) }
    [nil, 'https://googleusercontent.com.example.org/a', 'http://lh3.googleusercontent.com/a',
     'https://user@lh3.googleusercontent.com/a', 'https://example.org/a'].each do |url|
      assert_raises(RuntimeError) { fetch.call(url) }
    end
    url = 'https://lh3.googleusercontent.com/docs/a?token=test'
    fetch.call(url)
    assert_equal [[URI(url)]], requests
  end

  def test_source_url_is_never_used_for_missing_embedded_image
    def @service.get_document(_id)
      image = { imageProperties: { sourceUri: 'https://example.org/image.png' } }
      objects = { photo: { inlineObjectProperties: { embeddedObject: image } } }
      Google::Apis::DocsV1::Document.from_json(JSON.generate(body: { content: [] }, inlineObjects: objects))
    end

    out, = capture_io { @manager.read_with_images(document_id: 'doc') }
    assert_equal 'No embedded image available', JSON.parse(out).dig('images', 0, 'error')
  end

  def test_revision_is_from_the_last_write
    def @service.get_document(_id)
      Google::Apis::DocsV1::Document.from_json('{"body":{"content":[{"endIndex":21}]}}')
    end

    def @service.create_document(_doc)
      Google::Apis::DocsV1::Document.new(document_id: 'doc', revision_id: 'before')
    end

    def @service.batch_update_document(_id, _batch)
      Google::Apis::DocsV1::BatchUpdateDocumentResponse.from_json(
        '{"documentId":"doc","writeControl":{"requiredRevisionId":"after"}}'
      )
    end

    {
      insert_text: { document_id: 'doc', text: 'test' },
      append_text: { document_id: 'doc', text: 'test' },
      insert_image: { document_id: 'doc', image_url: 'https://example.org/photo.png' },
      create_document: { title: 'Test', content: 'test' }
    }.each do |method, args|
      out, = capture_io { @manager.public_send(method, **args) }
      assert_equal 'after', JSON.parse(out).fetch('revision_id'), method.to_s
    end
  end

  def test_suggestion_after_emoji_and_inline_object_uses_exact_docs_indices
    def @service.get_document(_id, suggestions_view_mode:)
      elements = [
        { startIndex: 1, endIndex: 3, textRun: { content: '😀' } },
        { startIndex: 3, endIndex: 4, inlineObjectElement: { inlineObjectId: 'image' } },
        { startIndex: 4, endIndex: 8, textRun: { content: 'fast' } },
        { startIndex: 8, endIndex: 9, textRun: { content: "\n" } }
      ]
      paragraph = { startIndex: 1, endIndex: 9, paragraph: { elements: elements } }
      Google::Apis::DocsV1::Document.from_json(JSON.generate(body: { content: [paragraph] }, revisionId: 'rev'))
    end

    out, = capture_io { @manager.read_ranges(document_id: 'doc') }
    result = JSON.parse(out, symbolize_names: true)
    paragraph = result.fetch(:paragraphs).first
    assert_equal "😀\uFFFCfast\n", paragraph.fetch(:text)
    target = paragraph.fetch(:text_ranges).find { |run| run[:text] == 'fast' }
    sent = []
    @service.define_singleton_method(:batch_update_document) do |_id, body, options:|
      sent << JSON.parse(body)
      '{"commentUpdateState":"ALL_SAVED"}'
    end
    capture_io do
      @manager.suggest('suggest-replace', target.merge(document_id: 'doc', revision_id: result[:revision_id], text: 'quick'))
    end
    assert_equal({ 'writeMode' => 'SUGGEST', 'requiredRevisionId' => 'rev' }, sent.first.fetch('writeControl'))
    assert_equal({ 'startIndex' => 4, 'endIndex' => 8 }, sent.first.dig('requests', 0, 'deleteContentRange', 'range'))
    assert_equal 4, sent.first.dig('requests', 1, 'insertText', 'location', 'index')
  end
end

class MarkdownTest < Minitest::Test
  class Docs
    attr_reader :batches

    def initialize
      @batches = []
    end

    def create_document(_document)
      Google::Apis::DocsV1::Document.new(document_id: 'doc')
    end

    def batch_update_document(_id, batch)
      @batches << JSON.parse(batch.to_json).fetch('requests')
      Google::Apis::DocsV1::BatchUpdateDocumentResponse.from_json(
        JSON.generate(writeControl: { requiredRevisionId: "rev-#{@batches.length}" })
      )
    end

    def get_document(_id)
      table = batches.last&.first&.fetch('insertTable')
      return Google::Apis::DocsV1::Document.from_json('{"body":{"content":[{"endIndex":21}]}}') unless table

      start = table.dig('location', 'index') + 1
      rows = Array.new(table.fetch('rows')) do |r|
        cells = Array.new(table.fetch('columns')) do |c|
          { content: [{ startIndex: start + 3 + r * 10 + c * 3 }] }
        end
        { tableCells: cells }
      end
      element = { startIndex: start, table: { tableRows: rows } }
      Google::Apis::DocsV1::Document.from_json(JSON.generate(body: { content: [element] }))
    end
  end

  def test_tables_keep_their_positions_and_cell_contents
    markdown = "😀 **A**\n| B | C |\n|---|---|\n| D | E |\nF\n| G |\n|---|\n| H |"
    [1, 10, 20].each do |start|
      service = Docs.new
      manager = DocsManager.allocate
      manager.instance_variable_set(:@docs_service, service)
      out, = capture_io do
        case start
        when 1 then manager.create_from_markdown(title: 'Test', markdown: markdown)
        when 10 then manager.insert_from_markdown(document_id: 'doc', markdown: markdown, index: start)
        when 20 then manager.insert_from_markdown(document_id: 'doc', markdown: markdown)
        end
      end

      assert_equal 2, JSON.parse(out).fetch('tables_inserted')
      assert_equal 'rev-5', JSON.parse(out).fetch('revision_id')
      text, second_table, second_cells, first_table, first_cells = service.batches
      assert_equal start + 3, text.dig(1, 'updateTextStyle', 'range', 'startIndex')
      assert_equal start + 8, second_table.dig(0, 'insertTable', 'location', 'index')
      assert_equal start + 5, first_table.dig(0, 'insertTable', 'location', 'index')
      assert_equal %w[H G], second_cells.map { |req| req.dig('insertText', 'text') }
      assert_equal %w[E D C B], first_cells.map { |req| req.dig('insertText', 'text') }
    end
  end
end
