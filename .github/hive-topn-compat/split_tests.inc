// Fork-only regression cases. Production behavior is unchanged; the overlay adds a friend peer.
#include <optional>
#include <vector>
#include <utility>

#include "column/chunk.h"
#include "column/chunk.h"
#include "column/chunk.h"
#include "column/fixed_length_column.h"
#include "common/runtime_profile.h"
#include "compute_env/query/file_scan_split_context.h"

namespace starrocks::connector {

class HivePartitionTopNValidationPeer {
public:
    static Status attach(HiveDataSource& source, HdfsScanner& scanner, RuntimeState* state,
                         TupleDescriptor* tuple, std::optional<int64_t> limit) {
        source._scanner = &scanner;
        source._tuple_desc = tuple;
        if (limit.has_value()) source._partition_topn.reset(*limit);
        return scanner.init(state, &source._scanner_ctx);
    }

    static const THdfsScanRange& range(const HiveDataSource& source) { return source._scan_range; }
};

class TopNBatchScanner final : public HdfsScanner {
public:
    explicit TopNBatchScanner(std::vector<size_t> batches) : _batches(std::move(batches)) {}
    int calls = 0;
    Status do_init(RuntimeState*, const HdfsScannerContext&) override { return Status::OK(); }
    Status do_open(RuntimeState*) override { return Status::OK(); }
    void do_close(RuntimeState*) noexcept override {}
    Status do_get_next(RuntimeState*, ChunkPtr* chunk) override {
        ++calls;
        if (_next == _batches.size()) {
            (*chunk)->reset();
            return Status::EndOfFile("fixture exhausted");
        }
        auto column = Int32Column::create();
        const size_t rows = _batches[_next++];
        for (size_t i = 0; i < rows; ++i) column->append(static_cast<int32_t>(i));
        auto output = std::make_shared<Chunk>();
        output->append_column(column, 1);
        *chunk = std::move(output);
        return Status::OK();
    }
private:
    std::vector<size_t> _batches;
    size_t _next = 0;
};

class TopNFileSplit final : public FileScanSplitContext {
public:
    std::unique_ptr<FileScanSplitContext> clone() override {
        auto copy = std::make_unique<TopNFileSplit>();
        copy->start_offset = start_offset;
        copy->end_offset = end_offset;
        return copy;
    }
};

class HivePartitionTopNCompatibilityTest : public ::testing::Test {
protected:
    void SetUp() override {
        state.init_instance_mem_tracker();
        TDescriptorTableBuilder builder;
        TTupleDescriptorBuilder tuple;
        TSlotDescriptorBuilder slot;
        tuple.add_slot(slot.column_name("id").type(TYPE_INT).id(1).nullable(true).build());
        tuple.build(&builder);
        DescriptorTbl* table = nullptr;
        ASSERT_OK(DescriptorTbl::create(&state, &pool, builder.desc_tbl(), &table, 4096));
        desc = table->get_tuple_descriptor(0);
        ASSERT_NE(nullptr, desc);
    }
    void attach(HiveDataSource& source, TopNBatchScanner& scanner, std::optional<int64_t> limit) {
        source.set_runtime_profile(&profile);
        ASSERT_OK(HivePartitionTopNValidationPeer::attach(source, scanner, &state, desc, limit));
    }
    RuntimeState state;
    ObjectPool pool;
    TupleDescriptor* desc = nullptr;
    RuntimeProfile profile{"HivePartitionTopNCompatibilityTest"};
};

TEST_F(HivePartitionTopNCompatibilityTest, sibling_sources_keep_independent_budgets) {
    THdfsScanNode node;
    node.__set_hive_partition_topn_limit(3);
    HiveDataSourceProvider provider(0, node);
    THdfsScanRange range;
    range.__set_partition_id(7);
    TopNBatchScanner first_scanner({2, 4096});
    TopNBatchScanner second_scanner({4096});
    HiveDataSource first(&provider, range);
    HiveDataSource second(&provider, range);
    attach(first, first_scanner, 3);
    attach(second, second_scanner, 3);
    ChunkPtr chunk;
    ASSERT_OK(first.get_next(&state, &chunk));
    EXPECT_EQ(2, chunk->num_rows());
    ASSERT_OK(second.get_next(&state, &chunk));
    EXPECT_EQ(3, chunk->num_rows());
    ASSERT_OK(first.get_next(&state, &chunk));
    EXPECT_EQ(1, chunk->num_rows());
    EXPECT_TRUE(first.get_next(&state, &chunk).is_end_of_file());
    EXPECT_TRUE(second.get_next(&state, &chunk).is_end_of_file());
    EXPECT_EQ(2, first_scanner.calls);
    EXPECT_EQ(1, second_scanner.calls);
}

TEST_F(HivePartitionTopNCompatibilityTest, child_after_exhausted_parent_starts_fresh) {
    THdfsScanNode node;
    HiveDataSourceProvider provider(0, node);
    THdfsScanRange range;
    TopNBatchScanner parent_scanner({4096});
    HiveDataSource parent(&provider, range);
    attach(parent, parent_scanner, 3);
    ChunkPtr chunk;
    ASSERT_OK(parent.get_next(&state, &chunk));
    EXPECT_EQ(3, chunk->num_rows());
    EXPECT_TRUE(parent.get_next(&state, &chunk).is_end_of_file());
    TopNBatchScanner child_scanner({4096});
    HiveDataSource child(&provider, range);
    attach(child, child_scanner, 3);
    ASSERT_OK(child.get_next(&state, &chunk));
    EXPECT_EQ(3, chunk->num_rows());
    EXPECT_EQ(1, child_scanner.calls);
}

TEST_F(HivePartitionTopNCompatibilityTest, underfilled_sibling_does_not_limit_other_source) {
    THdfsScanNode node;
    HiveDataSourceProvider provider(0, node);
    THdfsScanRange range;
    TopNBatchScanner short_scanner({1});
    TopNBatchScanner full_scanner({4096});
    HiveDataSource short_source(&provider, range);
    HiveDataSource full_source(&provider, range);
    attach(short_source, short_scanner, 3);
    attach(full_source, full_scanner, 3);
    ChunkPtr chunk;
    ASSERT_OK(short_source.get_next(&state, &chunk));
    EXPECT_EQ(1, chunk->num_rows());
    EXPECT_TRUE(short_source.get_next(&state, &chunk).is_end_of_file());
    ASSERT_OK(full_source.get_next(&state, &chunk));
    EXPECT_EQ(3, chunk->num_rows());
}

TEST_F(HivePartitionTopNCompatibilityTest, empty_batches_do_not_spend_budget_or_force_extra_reads) {
    THdfsScanNode node;
    HiveDataSourceProvider provider(0, node);
    THdfsScanRange range;
    TopNBatchScanner scanner({0, 0, 2, 0, 4096, 4096});
    HiveDataSource source(&provider, range);
    attach(source, scanner, 3);
    ChunkPtr chunk;
    ASSERT_OK(source.get_next(&state, &chunk));
    EXPECT_EQ(2, chunk->num_rows());
    ASSERT_OK(source.get_next(&state, &chunk));
    EXPECT_EQ(1, chunk->num_rows());
    EXPECT_TRUE(source.get_next(&state, &chunk).is_end_of_file());
    EXPECT_EQ(5, scanner.calls);
}

TEST_F(HivePartitionTopNCompatibilityTest, absent_or_disabled_budget_keeps_untrimmed_batches) {
    THdfsScanNode node;
    HiveDataSourceProvider provider(0, node);
    THdfsScanRange range;
    for (const auto limit : {std::optional<int64_t>{}, std::optional<int64_t>{0}, std::optional<int64_t>{-1}}) {
        TopNBatchScanner scanner({4096, 17});
        HiveDataSource source(&provider, range);
        attach(source, scanner, limit);
        ChunkPtr chunk;
        ASSERT_OK(source.get_next(&state, &chunk));
        EXPECT_EQ(4096, chunk->num_rows());
        ASSERT_OK(source.get_next(&state, &chunk));
        EXPECT_EQ(17, chunk->num_rows());
        EXPECT_TRUE(source.get_next(&state, &chunk).is_end_of_file());
    }
}

TEST_F(HivePartitionTopNCompatibilityTest, split_open_applies_offsets_and_keeps_partition_identity) {
    THdfsScanNode node;
    node.__set_hive_partition_topn_limit(3);
    HiveDataSourceProvider provider(0, node);
    for (auto format : {THdfsFileFormat::ORC, THdfsFileFormat::PARQUET}) {
        THdfsScanRange range;
        range.__set_partition_id(7);
        range.__set_relative_path("same-partition-file");
        range.__set_file_format(format);
        range.__set_file_length(0); // Stop after the real split-offset setup; no external file needed.
        TopNFileSplit split;
        split.start_offset = 64;
        split.end_offset = 192;
        HiveDataSource source(&provider, range);
        source.set_split_context(&split);
        ASSERT_OK(source.open(&state));
        const auto& child = HivePartitionTopNValidationPeer::range(source);
        EXPECT_EQ(64, child.offset);
        EXPECT_EQ(128, child.length);
        EXPECT_EQ(7, child.partition_id);
        EXPECT_EQ("same-partition-file", child.relative_path);
        EXPECT_EQ(format, child.file_format);
        ChunkPtr chunk;
        EXPECT_TRUE(source.get_next(&state, &chunk).is_end_of_file());
    }
}

} // namespace starrocks::connector
