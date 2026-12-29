# frozen_string_literal: true

module ArchiveEngine
  # What an application tells the engine about one thing to archive. The engine
  # never decides which rows belong together: that is all here.
  #
  # Predicates and expressions are SQL written by the application, never input
  # from a request. The row is available as `t`.
  class Scope
    NAME = /\A[a-z_][a-z0-9_]*\z/

    # @return [Integer]
    attr_reader :scope_id

    # @return [String] lowercase name, for example 'course_commands'
    def scope_type
      raise NotImplementedError
    end

    # @return [Integer, nil] the one learner whose data is inside
    def subject_user_id; end

    # @return [Hash{String => String}] table name to SQL predicate
    def selections
      raise NotImplementedError
    end

    # Tables that are deliberately left out. Only read when complete? is true.
    def excluded_tables
      []
    end

    # @return [Hash{String => Array<String>}] columns removed from every row
    def excluded_columns
      {}
    end

    # When true, the engine refuses to archive while any table of the database
    # is neither selected nor excluded. For scopes that claim "everything about".
    def complete?
      false
    end

    # @return [String, nil] SQL for the weight of one row. One when nil.
    def units(_table); end

    # @return [String, nil] SQL ORDER BY. The primary key when nil.
    def order(_table); end

    # Raises ArchiveEngine::Invalid when ownership or references are unsound.
    # Runs inside the read-only snapshot, before any row is read.
    def validate!(_db); end

    # Files kept with the rows. Which files there are is decided here, inside
    # the snapshot. Their bytes are read afterwards, so a slow download never
    # holds the snapshot open: chunks must be lazy and must not use `db`.
    # @return [Enumerable<Array(Object, Enumerable<String>)>] id and binary chunks
    def blobs(_db)
      []
    end
  end
end
