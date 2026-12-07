#ifndef IR_CORE_H
#define IR_CORE_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct IrHandle IrHandle;

void ir_free_string(char* ptr);

IrHandle* ir_create(const char* app_data_dir, const char* db_path_opt, const char* model_dir_opt);
void ir_destroy(IrHandle* handle);

char* ir_get_app_status(IrHandle* handle);
char* ir_configure_workspace(IrHandle* handle, const char* model_dir, const char* db_path_opt);

char* ir_get_tree(IrHandle* handle);
char* ir_get_node(IrHandle* handle, int64_t node_id);
char* ir_create_node(IrHandle* handle, const char* json_input);
char* ir_patch_node(IrHandle* handle, int64_t node_id, const char* json_updates);
char* ir_reorder_node(IrHandle* handle, int64_t node_id, int64_t target_id, const char* position);

char* ir_create_extract(IrHandle* handle, int64_t node_id, const char* selected_text);
char* ir_create_cloze(IrHandle* handle, int64_t node_id, const char* selected_text);

char* ir_get_queue(IrHandle* handle, int32_t limit, bool force_recompute);
char* ir_review_item(IrHandle* handle, int64_t node_id, int32_t grade_raw, int64_t duration_ms);
char* ir_topic_action(IrHandle* handle, int64_t node_id, const char* action, int64_t duration_ms);
char* ir_undo_last(IrHandle* handle);

char* ir_search_nodes(IrHandle* handle, const char* query, int32_t limit);

char* ir_import_supermemo(IrHandle* handle, const char* xml_path, const char* history_path_opt);
char* ir_import_markdown(IrHandle* handle, const char* md_path, int64_t parent_id, double priority);
char* ir_import_web_url(IrHandle* handle, const char* url, int64_t parent_id, double priority);

char* ir_list_mappings(IrHandle* handle);
char* ir_activate_mapping(IrHandle* handle, const char* profile_name);
char* ir_run_benchmark(IrHandle* handle);

char* ir_get_settings(IrHandle* handle);
char* ir_update_settings(IrHandle* handle, const char* json_updates);
char* ir_flush_state(IrHandle* handle);

char* ir_get_stats(IrHandle* handle);
char* ir_export_collection(IrHandle* handle, int64_t root_id, const char* format, const char* output_path);
char* ir_prepare_kopia_staging(IrHandle* handle, bool include_media);

#ifdef __cplusplus
}
#endif

#endif /* IR_CORE_H */
