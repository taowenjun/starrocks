from pathlib import Path
header=Path('be/src/connector/hive/hive_connector.h')
s=header.read_text(encoding='utf-8')
anchor='class HiveDataSource final : public DataSource {\n'
assert s.count(anchor)==1
s=s.replace(anchor, anchor+'    friend class HivePartitionTopNValidationPeer; // Fork-only test access.\n',1)
header.write_text(s,encoding='utf-8',newline='\n')
test=Path('be/test/connector/hive/hive_connector_test.cpp')
s=test.read_text(encoding='utf-8')
assert 'HivePartitionTopNCompatibilityTest' not in s
extra=(Path(__file__).resolve().parent/'split_tests.inc').read_text(encoding='utf-8')
assert extra.count('TEST_F(HivePartitionTopNCompatibilityTest,')==6
test.write_text(s+'\n'+extra,encoding='utf-8',newline='\n')
