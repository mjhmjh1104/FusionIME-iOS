// Build-time reader for the original LatinIME dictionaries. No user history is
// opened or exported; the files passed here are the bundled main_*.dict files.
#include "Engine/dictionary/structure/dictionary_structure_with_buffer_policy_factory.h"
#include "Engine/suggest/core/dictionary/dictionary.h"
#include <cstdio>
#include <sys/stat.h>
int main(int argc, char **argv) {
  if (argc != 2) return 1;
  struct stat info{};
  if (stat(argv[1], &info) != 0 || info.st_size > INT32_MAX) return 2;
  auto policy=latinime::DictionaryStructureWithBufferPolicyFactory::newPolicyForExistingDictFile(argv[1],0,int(info.st_size),false);
  if (!policy) return 3;
  JNIEnv env;
  latinime::Dictionary dictionary(&env,std::move(policy));
  int token=0;
  do {
    int codes[MAX_WORD_LENGTH]={},count=0;
    token=dictionary.getNextWordAndNextToken(token,codes,&count);
    if (count<=0) continue;
    std::printf("%d\t",dictionary.getProbability(latinime::CodePointArrayView(codes,count)));
    for (int i=0;i<count;++i) std::printf(i ? ",%x":"%x",codes[i]);
    std::putchar('\n');
  } while (token!=0);
}
