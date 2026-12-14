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
      text, second_table, second_cells, first_table, first_cells = service.batches
      assert_equal start + 3, text.dig(1, 'updateTextStyle', 'range', 'startIndex')
      assert_equal start + 8, second_table.dig(0, 'insertTable', 'location', 'index')
      assert_equal start + 5, first_table.dig(0, 'insertTable', 'location', 'index')
      assert_equal %w[H G], second_cells.map { |req| req.dig('insertText', 'text') }
      assert_equal %w[E D C B], first_cells.map { |req| req.dig('insertText', 'text') }
    end
  end
end
